import Foundation

public final class ProviderRegistry: @unchecked Sendable {
    private let providers: [ProviderID: any AccountProvider]

    public init(providers: [any AccountProvider]? = nil) {
        let list = providers ?? [
            AntigravityProvider(),
            CodexProvider(),
            ClaudeProvider(),
            GeminiCLIProvider(),
        ]
        var map: [ProviderID: any AccountProvider] = [:]
        for p in list {
            map[p.id] = p
        }
        self.providers = map
    }

    public func provider(for id: ProviderID) -> any AccountProvider {
        guard let provider = providers[id] else {
            fatalError("Missing provider implementation for \(id.rawValue)")
        }
        return provider
    }

    public var allProviders: [any AccountProvider] {
        ProviderID.allCases.compactMap { providers[$0] }
    }
}
