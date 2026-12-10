import Foundation
import AgentSwitchCore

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
