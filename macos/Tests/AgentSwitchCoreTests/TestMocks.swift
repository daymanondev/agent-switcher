import Foundation
import XCTest
import CryptoKit
@testable import AgentSwitchCore

final class InMemoryKeychainService: KeychainServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: String] = [:] // key: "\(service)\0\(account)"

    private func key(_ service: String, _ account: String) -> String {
        "\(service)\0\(account)"
    }

    func findGenericPassword(service: String, account: String) async throws -> String? {
        lock.withLock {
            store[key(service, account)]
        }
    }

    func addGenericPassword(
        service: String,
        account: String,
        secret: String,
        updateExisting: Bool = true
    ) async throws {
        try lock.withLock {
            let k = key(service, account)
            if !updateExisting, store[k] != nil {
                throw AgentSwitchError.keychainError(message: "Duplicate item", exitCode: 45)
            }
            store[k] = secret
        }
    }

    func deleteGenericPassword(service: String, account: String) async throws -> Bool {
        lock.withLock {
            store.removeValue(forKey: key(service, account)) != nil
        }
    }

    func listAccounts(service: String, prefix: String = "") async throws -> [String] {
        lock.withLock {
            let marker = "\(service)\0"
            return store.keys.compactMap { k in
                guard k.hasPrefix(marker) else { return nil }
                let acct = String(k.dropFirst(marker.count))
                return acct.hasPrefix(prefix) ? acct : nil
            }.sorted()
        }
    }
}

final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (URLRequest) throws -> HTTPResponse
    private(set) var recordedRequests: [URLRequest] = []

    init(handler: @escaping (URLRequest) throws -> HTTPResponse) {
        self.handler = handler
    }

    func setHandler(_ handler: @escaping (URLRequest) throws -> HTTPResponse) {
        lock.withLock {
            self.handler = handler
        }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let currentHandler: (URLRequest) throws -> HTTPResponse = lock.withLock {
            recordedRequests.append(request)
            return handler
        }
        return try currentHandler(request)
    }
}

final class MockBrowserOpener: BrowserOpening, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var openedURLs: [URL] = []
    private let onOpen: ((URL) -> Void)?

    init(onOpen: ((URL) -> Void)? = nil) {
        self.onOpen = onOpen
    }

    @discardableResult
    func open(_ url: URL) -> Bool {
        lock.lock()
        openedURLs.append(url)
        lock.unlock()
        onOpen?(url)
        return true
    }
}

final class MockAgyUsageRunner: AgyUsageRunning, @unchecked Sendable {
    private let result: AgyUsageCommandData?

    init(result: AgyUsageCommandData? = nil) {
        self.result = result
    }

    func fetchUsage(for payload: AntigravityPayload) async throws -> AgyUsageCommandData? {
        result
    }
}

enum TestFixtures {
    static func makeJWT(claims: [String: Any]) -> String {
        let headerData = try! JSONSerialization.data(withJSONObject: ["alg": "RS256", "typ": "JWT"])
        let payloadData = try! JSONSerialization.data(withJSONObject: claims)
        return "\(headerData.base64URLEncodedString()).\(payloadData.base64URLEncodedString()).signature"
    }

    static func tempDirectory(prefix: String = "agentswitch-test") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Lock-protected box for handing a value from a `@Sendable` callback back to a test.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

enum TestRequestHelpers {
    static func query(of url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } },
                          uniquingKeysWith: { first, _ in first })
    }

    static func formFields(ofBody data: Data?) -> [String: String] {
        let body = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let items = URLComponents(string: "https://form.invalid/?\(body)")?.queryItems ?? []
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } },
                          uniquingKeysWith: { first, _ in first })
    }

    static func jsonBody(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    /// S256 code challenge a PKCE verifier must produce.
    static func codeChallenge(forVerifier verifier: String) -> String {
        Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncodedString()
    }
}

extension XCTestCase {
    /// Starts a remote (login-link) sign-in and waits until its loopback server is listening.
    /// Returns the pending link's handle, the `state` embedded in it, and the running flow.
    func startRemoteSignIn<Output>(
        browser: MockBrowserOpener,
        _ start: @escaping @Sendable (@escaping PendingSignInReporter) async throws -> Output
    ) async throws -> (pending: PendingBrowserSignIn, state: String, task: Task<Output, Error>) {
        let reported = expectation(description: "pending sign-in reported")
        let box = Locked<PendingBrowserSignIn?>(nil)
        let task = Task {
            try await start { pending in
                box.set(pending)
                reported.fulfill()
            }
        }
        await fulfillment(of: [reported], timeout: 5)

        let pending = try XCTUnwrap(box.get())
        // The link is published just before the server starts waiting for its callback.
        for _ in 0..<200 where !pending.isWaitingForCallback {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(pending.isWaitingForCallback)
        XCTAssertTrue(browser.openedURLs.isEmpty, "Remote sign-in must not open a browser on this Mac")
        XCTAssertFalse(pending.opensLocalBrowser)
        XCTAssertGreaterThan(pending.timeRemaining, 500)

        let query = TestRequestHelpers.query(of: pending.authorizationURL)
        XCTAssertEqual(query["redirect_uri"], pending.redirectURI)
        XCTAssertEqual(query["code_challenge_method"], "S256")
        return (pending, try XCTUnwrap(query["state"]), task)
    }
}
