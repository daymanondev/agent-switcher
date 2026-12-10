import Foundation
@preconcurrency import Dispatch
import CryptoKit
import Darwin

public struct PKCEPair: Sendable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let state: String

    public static func generate() -> PKCEPair {
        var verifierBytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, verifierBytes.count, &verifierBytes)
        let verifier = Data(verifierBytes).base64URLEncodedString()

        let challengeDigest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = Data(challengeDigest).base64URLEncodedString()

        var stateBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, stateBytes.count, &stateBytes)
        let state = Data(stateBytes).base64URLEncodedString()

        return PKCEPair(codeVerifier: verifier, codeChallenge: challenge, state: state)
    }
}

public struct OAuthCallbackResult: Sendable, Equatable {
    public let code: String
    public let state: String?
}

/// Lightweight local HTTP callback server bound to 127.0.0.1 for PKCE OAuth flows.
public final class LoopbackOAuthServer: @unchecked Sendable {
    public let port: UInt16
    public let callbackPath: String

    private let listenFD: Int32
    private let lock = NSLock()
    private var isClosed = false

    public init(port: UInt16 = 0, callbackPath: String = "/oauth2callback") throws {
        self.callbackPath = callbackPath.hasPrefix("/") ? callbackPath : "/\(callbackPath)"

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AgentSwitchError.oauthFailed("Could not open loopback socket (errno \(errno))")
        }

        var reuseAddr: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let errNo = errno
            Darwin.close(fd)
            if port != 0 && errNo == EADDRINUSE {
                throw AgentSwitchError.oauthFailed(
                    "Local callback port \(port) is already in use. Close any active `codex login` terminal session and try again."
                )
            }
            throw AgentSwitchError.oauthFailed("Could not bind 127.0.0.1:\(port) (errno \(errNo))")
        }

        guard Darwin.listen(fd, 8) == 0 else {
            let errNo = errno
            Darwin.close(fd)
            throw AgentSwitchError.oauthFailed("Could not listen on loopback port (errno \(errNo))")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &len)
            }
        }
        guard nameResult == 0 else {
            Darwin.close(fd)
            throw AgentSwitchError.oauthFailed("Failed to resolve bound loopback port")
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
    }

    public var redirectURI: String {
        let host = callbackPath == "/auth/callback" ? "localhost" : "127.0.0.1"
        return "http://\(host):\(port)\(callbackPath)"
    }

    public func waitForCallback(
        expectedState: String,
        timeoutSeconds: TimeInterval = 180
    ) async throws -> OAuthCallbackResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let onceLock = NSLock()
                var resumed = false
                func finish(_ result: Result<OAuthCallbackResult, Error>) {
                    onceLock.lock()
                    defer { onceLock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    self.close()
                    continuation.resume(with: result)
                }

                let timeoutWork = DispatchWorkItem {
                    finish(.failure(AgentSwitchError.oauthFailed("Sign-in timed out waiting for browser callback.")))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)

                DispatchQueue.global(qos: .userInitiated).async {
                    defer { timeoutWork.cancel() }

                    while true {
                        var clientAddr = sockaddr_in()
                        var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                        let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                                Darwin.accept(self.listenFD, sockPtr, &clientLen)
                            }
                        }

                        if clientFD < 0 {
                            if errno == EINTR { continue }
                            if self.closedStatus {
                                finish(.failure(AgentSwitchError.oauthCancelled))
                            } else {
                                finish(.failure(AgentSwitchError.oauthFailed("Loopback accept failed (errno \(errno))")))
                            }
                            return
                        }

                        let outcome = self.handleClientSocket(clientFD, expectedState: expectedState)
                        Darwin.close(clientFD)

                        switch outcome {
                        case .ignoreRequest:
                            // E.g. browser requested /favicon.ico before/after callback; keep listening.
                            continue
                        case .completed(let res):
                            finish(res)
                            return
                        }
                    }
                }
            }
        } onCancel: {
            self.close()
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private var closedStatus: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosed
    }

    private enum ClientOutcome {
        case ignoreRequest
        case completed(Result<OAuthCallbackResult, Error>)
    }

    private func handleClientSocket(_ clientFD: Int32, expectedState: String) -> ClientOutcome {
        var buffer = [UInt8](repeating: 0, count: 16384)
        let bytesRead = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard bytesRead > 0 else {
            return .ignoreRequest
        }

        let requestString = String(bytes: buffer[0..<bytesRead], encoding: .utf8) ?? ""
        guard let firstLine = requestString.components(separatedBy: "\r\n").first else {
            return .ignoreRequest
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            return .ignoreRequest
        }
        let target = String(parts[1])
        guard let components = URLComponents(string: "http://localhost\(target)") else {
            return .ignoreRequest
        }

        if components.path != callbackPath {
            sendHTTPResponse(clientFD, status: "404 Not Found", body: "<html><body>Not found</body></html>")
            return .ignoreRequest
        }

        let queryItems = components.queryItems ?? []
        let queryMap = Dictionary(
            queryItems.compactMap { item -> (String, String)? in
                guard let val = item.value else { return nil }
                return (item.name, val)
            },
            uniquingKeysWith: { first, _ in first }
        )

        if let oauthError = queryMap["error"] {
            let desc = queryMap["error_description"] ?? oauthError
            sendHTTPResponse(
                clientFD,
                status: "400 Bad Request",
                body: Self.htmlPage(
                    title: "Sign-in Failed",
                    message: "Authentication failed: \(desc). You can close this tab and return to Agent Switch.",
                    isError: true
                )
            )
            return .completed(.failure(AgentSwitchError.oauthFailed(desc)))
        }

        if let returnedState = queryMap["state"], returnedState != expectedState {
            sendHTTPResponse(
                clientFD,
                status: "400 Bad Request",
                body: Self.htmlPage(
                    title: "State Mismatch",
                    message: "Invalid OAuth state parameter. Please try again from Agent Switch.",
                    isError: true
                )
            )
            return .completed(.failure(AgentSwitchError.oauthFailed("OAuth state mismatch")))
        }

        guard let code = queryMap["code"], !code.isEmpty else {
            sendHTTPResponse(
                clientFD,
                status: "400 Bad Request",
                body: Self.htmlPage(
                    title: "Missing Authorization Code",
                    message: "No authorization code was returned. Please try again.",
                    isError: true
                )
            )
            return .completed(.failure(AgentSwitchError.oauthFailed("Missing authorization code in callback")))
        }

        sendHTTPResponse(
            clientFD,
            status: "200 OK",
            body: Self.htmlPage(
                title: "Sign-in Complete",
                message: "Your account is connected. You can close this tab and return to Agent Switch.",
                isError: false
            )
        )
        return .completed(.success(OAuthCallbackResult(code: code, state: queryMap["state"])))
    }

    private func sendHTTPResponse(_ clientFD: Int32, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(bodyData)
        payload.withUnsafeBytes { rawBuffer in
            guard let ptr = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < payload.count {
                let sent = Darwin.send(clientFD, ptr.advanced(by: totalSent), payload.count - totalSent, 0)
                if sent <= 0 { break }
                totalSent += sent
            }
        }
    }

    private static func htmlPage(title: String, message: String, isError: Bool) -> String {
        let accent = isError ? "#ef4444" : "#10b981"
        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <title>Agent Switch — \(title)</title>
          <style>
            body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #111827; color: #f9fafb; display: flex; align-items: center; justify-content: center; height: 100vh; margin: 0; }
            .card { background: #1f2937; border: 1px solid #374151; border-radius: 14px; padding: 28px 32px; max-width: 420px; text-align: center; box-shadow: 0 20px 40px rgba(0,0,0,0.4); }
            .dot { width: 12px; height: 12px; border-radius: 999px; background: \(accent); display: inline-block; margin-right: 8px; }
            h1 { font-size: 18px; margin: 0 0 10px; display: flex; align-items: center; justify-content: center; }
            p { font-size: 14px; color: #d1d5db; line-height: 1.5; margin: 0; }
          </style>
        </head>
        <body>
          <div class="card">
            <h1><span class="dot"></span>\(title)</h1>
            <p>\(message)</p>
          </div>
        </body>
        </html>
        """
    }
}
