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

/// How a PKCE browser sign-in is started.
public struct BrowserSignInOptions: Sendable, Equatable {
    /// Shared by both sign-in targets: long enough to relay a link through chat and get the
    /// callback URL back. The user can cancel at any time.
    public static let defaultTimeoutSeconds: TimeInterval = 600

    /// Seconds the loopback server keeps listening for the callback.
    public let timeoutSeconds: TimeInterval
    /// `false` for a remote sign-in: the link goes to someone else and no browser opens here.
    public let opensLocalBrowser: Bool

    public init(
        timeoutSeconds: TimeInterval = BrowserSignInOptions.defaultTimeoutSeconds,
        opensLocalBrowser: Bool = true
    ) {
        self.timeoutSeconds = timeoutSeconds
        self.opensLocalBrowser = opensLocalBrowser
    }

    /// Sign in with the default browser on this Mac.
    public static let local = BrowserSignInOptions()
    /// Send the login link to another device and paste the callback URL back.
    public static let remote = BrowserSignInOptions(opensLocalBrowser: false)
}

/// Receives the pending sign-in as soon as the loopback server is listening.
public typealias PendingSignInReporter = @Sendable (PendingBrowserSignIn) -> Void

/// An in-progress browser sign-in, published while the loopback server waits so the UI can relay
/// the login link to another device and feed the resulting callback URL back.
public struct PendingBrowserSignIn: Sendable {
    public let authorizationURL: URL
    /// Loopback URL the provider redirects to after sign-in; the remote side sends this back.
    public let redirectURI: String
    public let expiresAt: Date
    public let opensLocalBrowser: Bool

    private let server: LoopbackOAuthServer

    init(
        authorizationURL: URL,
        redirectURI: String,
        expiresAt: Date,
        opensLocalBrowser: Bool,
        server: LoopbackOAuthServer
    ) {
        self.authorizationURL = authorizationURL
        self.redirectURI = redirectURI
        self.expiresAt = expiresAt
        self.opensLocalBrowser = opensLocalBrowser
        self.server = server
    }

    public var timeRemaining: TimeInterval {
        max(0, expiresAt.timeIntervalSinceNow)
    }

    /// True once the callback has arrived (from a browser or a pasted URL) and the provider is
    /// exchanging the code.
    public var isAnswered: Bool {
        server.isAnswered
    }

    /// True while the loopback server is still listening for this sign-in's callback.
    var isWaitingForCallback: Bool {
        server.isWaitingForCallback
    }

    /// Completes the sign-in from a callback URL pasted by the user (e.g. relayed from another
    /// device). Throws when the URL is not a matching callback; the sign-in keeps waiting so the
    /// user can paste again.
    @discardableResult
    public func submit(callbackURL: String) throws -> OAuthCallbackResult {
        try server.submitCallback(callbackURL)
    }
}

/// Lightweight local HTTP callback server bound to 127.0.0.1 for PKCE OAuth flows.
public final class LoopbackOAuthServer: @unchecked Sendable {
    public let port: UInt16
    public let callbackPath: String

    private let listenFD: Int32
    private let lock = NSLock()
    private var isClosed = false
    /// Registered for the lifetime of `waitForCallback` so `submitCallback` can finish that wait.
    private var pendingWait: (expectedState: String, finish: (Result<OAuthCallbackResult, Error>) -> Void)?
    /// Flips once the pending wait has been resolved by a callback, timeout, or cancellation.
    private var answered = false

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
        timeoutSeconds: TimeInterval = BrowserSignInOptions.defaultTimeoutSeconds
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
                    self.lock.lock()
                    self.pendingWait = nil
                    self.answered = true
                    self.lock.unlock()
                    self.close()
                    continuation.resume(with: result)
                }

                self.lock.lock()
                self.pendingWait = (expectedState: expectedState, finish: finish)
                self.lock.unlock()

                let timeoutWork = DispatchWorkItem {
                    finish(.failure(AgentSwitchError.oauthFailed("Sign-in timed out waiting for the callback. Start again to get a new login link.")))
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

    /// Finishes the pending wait from a callback URL relayed by hand (remote sign-in). Throws
    /// when the URL is not a valid callback for this sign-in and leaves the wait running.
    @discardableResult
    public func submitCallback(_ pastedURL: String) throws -> OAuthCallbackResult {
        let trimmed = pastedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let components = URLComponents(string: trimmed) else {
            throw AgentSwitchError.oauthFailed(
                "That text is not a URL. Paste the full address from the browser after sign-in."
            )
        }

        lock.lock()
        let wait = pendingWait
        lock.unlock()
        guard let wait else {
            throw AgentSwitchError.oauthFailed(
                "No sign-in is waiting. Start sign-in again before pasting the callback URL."
            )
        }

        switch evaluateCallback(path: components.path, queryItems: components.queryItems ?? [], expectedState: wait.expectedState) {
        case .accepted(let result):
            wait.finish(.success(result))
            return result
        case .rejected(_, _, let error):
            throw error
        case .notFound:
            throw AgentSwitchError.oauthFailed(
                "That URL is not a sign-in callback. Sign in first, then copy the full URL the browser lands on."
            )
        }
    }

    private var closedStatus: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isClosed
    }

    /// True once a callback, timeout, or cancellation has resolved the pending wait.
    public var isAnswered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return answered
    }

    /// True while `waitForCallback` is suspended and can still be resolved.
    var isWaitingForCallback: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingWait != nil
    }

    private enum ClientOutcome {
        case ignoreRequest
        case completed(Result<OAuthCallbackResult, Error>)
    }

    private enum CallbackVerdict {
        /// Not a request for the callback path; keep listening.
        case notFound
        case rejected(title: String, message: String, error: AgentSwitchError)
        case accepted(OAuthCallbackResult)
    }

    /// Judges a callback request the same way whether it arrives over the loopback socket or is
    /// pasted by the user.
    private func evaluateCallback(
        path: String,
        queryItems: [URLQueryItem],
        expectedState: String
    ) -> CallbackVerdict {
        guard path == callbackPath else { return .notFound }

        let queryMap = Dictionary(
            queryItems.compactMap { item -> (String, String)? in
                guard let val = item.value else { return nil }
                return (item.name, val)
            },
            uniquingKeysWith: { first, _ in first }
        )

        if let oauthError = queryMap["error"] {
            let desc = queryMap["error_description"] ?? oauthError
            return .rejected(
                title: "Sign-in Failed",
                message: "Authentication failed: \(desc). You can close this tab and return to Agent Switch.",
                error: AgentSwitchError.oauthFailed(desc)
            )
        }

        if let returnedState = queryMap["state"], returnedState != expectedState {
            return .rejected(
                title: "State Mismatch",
                message: "Invalid OAuth state parameter. Please try again from Agent Switch.",
                error: AgentSwitchError.oauthFailed(
                    "OAuth state mismatch. This callback belongs to a different login link — sign in again from the most recent link."
                )
            )
        }

        guard let code = queryMap["code"], !code.isEmpty else {
            return .rejected(
                title: "Missing Authorization Code",
                message: "No authorization code was returned. Please try again.",
                error: AgentSwitchError.oauthFailed(
                    "No authorization code in the pasted URL. Copy the full address after the sign-in finishes."
                )
            )
        }

        return .accepted(OAuthCallbackResult(code: code, state: queryMap["state"]))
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

        switch evaluateCallback(
            path: components.path,
            queryItems: components.queryItems ?? [],
            expectedState: expectedState
        ) {
        case .notFound:
            sendHTTPResponse(clientFD, status: "404 Not Found", body: "<html><body>Not found</body></html>")
            return .ignoreRequest
        case .rejected(let title, let message, let error):
            sendHTTPResponse(
                clientFD,
                status: "400 Bad Request",
                body: Self.htmlPage(title: title, message: message, isError: true)
            )
            return .completed(.failure(error))
        case .accepted(let result):
            sendHTTPResponse(
                clientFD,
                status: "200 OK",
                body: Self.htmlPage(
                    title: "Sign-in Complete",
                    message: "Your account is connected. You can close this tab and return to Agent Switch.",
                    isError: false
                )
            )
            return .completed(.success(result))
        }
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

extension LoopbackOAuthServer {
    /// Hands an in-progress sign-in (login link + relay handle) to the caller's reporter.
    func reportPendingSignIn(
        authorizationURL: URL,
        options: BrowserSignInOptions,
        to reporter: PendingSignInReporter?
    ) {
        guard let reporter else { return }
        reporter(PendingBrowserSignIn(
            authorizationURL: authorizationURL,
            redirectURI: redirectURI,
            expiresAt: Date().addingTimeInterval(options.timeoutSeconds),
            opensLocalBrowser: options.opensLocalBrowser,
            server: self
        ))
    }
}
