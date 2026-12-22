import Foundation

public final class ClaudeProvider: AccountProvider, @unchecked Sendable {
    public static let keychainService = "claude-switcher"
    public static let profilePrefix = "claude-profile:"
    public static let activeKeychainService = "Claude Code-credentials"

    public let id: ProviderID = .claude
    public let displayName: String = "Claude"
    public let iconSystemName: String = "brain.head.profile"
    public let supportsAPIKey: Bool = false

    private let keychain: KeychainServicing
    private let profileStore: ProfileStoring
    private let activeAccountName: String
    private let claudeJSONURL: URL
    private let transport: HTTPTransport
    private let oauthService: ClaudeOAuthService
    private let usageClient: ClaudeUsageClient

    public init(
        keychain: KeychainServicing = MacKeychainService(),
        profileStore: ProfileStoring = FileProfileStore(),
        activeAccountName: String = NSUserName(),
        claudeJSONURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: ClaudeOAuthService? = nil,
        usageClient: ClaudeUsageClient? = nil
    ) {
        self.keychain = keychain
        self.profileStore = profileStore
        self.activeAccountName = activeAccountName
        self.claudeJSONURL = claudeJSONURL ?? Self.defaultClaudeJSONURL()
        self.transport = transport
        let resolvedOAuth = oauthService ?? ClaudeOAuthService(transport: transport)
        self.oauthService = resolvedOAuth
        self.usageClient = usageClient ?? ClaudeUsageClient(transport: transport, oauthService: resolvedOAuth)
    }

    public static func defaultClaudeJSONURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    public func getActiveSession() async throws -> ActiveSessionInfo? {
        guard let activePayload = try await readActiveCredential() else {
            return nil
        }

        let profiles = (try? await listProfiles()) ?? []
        let matched = profiles.first(where: { $0.isActive })

        return ActiveSessionInfo(
            provider: .claude,
            email: activePayload.email ?? activePayload.displayName,
            matchedAlias: matched?.alias,
            authMode: activePayload.claudeAiOauth.subscriptionType ?? "oauth"
        )
    }

    public func listProfiles() async throws -> [AccountProfileSummary] {
        let aliases = try profileStore.listAliases(provider: .claude)
        let activePayload = try? await readActiveCredential()

        var summaries: [AccountProfileSummary] = []
        for alias in aliases {
            do {
                guard let payload = try profileStore.load(ClaudeProfilePayload.self, provider: .claude, alias: alias) else {
                    continue
                }
                let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false
                let planLabel = ClaudeQuotaNormalizer.formatPlanDisplayName(
                    subscriptionType: payload.claudeAiOauth.subscriptionType,
                    rateLimitTier: payload.claudeAiOauth.rateLimitTier
                )

                summaries.append(AccountProfileSummary(
                    provider: .claude,
                    alias: alias,
                    email: payload.email ?? payload.displayName,
                    planLabel: planLabel,
                    authMode: payload.claudeAiOauth.subscriptionType ?? "oauth",
                    isActive: isActive,
                    isExpired: payload.claudeAiOauth.isExpired(),
                    quota: nil
                ))
            } catch {
                summaries.append(AccountProfileSummary(
                    provider: .claude,
                    alias: alias,
                    email: nil,
                    planLabel: nil,
                    authMode: nil,
                    isActive: false,
                    isExpired: true,
                    quota: AccountQuota(
                        tierId: "unknown",
                        tierDisplayName: "Corrupt profile",
                        isPaidTier: false,
                        isUsable: false,
                        overallScore: 0,
                        errorMessage: error.localizedDescription
                    )
                ))
            }
        }

        return summaries.sorted { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
    }

    public func listProfilesWithQuota() async throws -> [AccountProfileSummary] {
        let profiles = try await listProfiles()
        guard !profiles.isEmpty else { return [] }

        return await withTaskGroup(of: (Int, AccountProfileSummary).self) { group in
            for (index, profile) in profiles.enumerated() {
                group.addTask { [self] in
                    let enriched = await self.enrichWithQuota(profile: profile)
                    return (index, enriched)
                }
            }

            var results = Array(repeating: profiles[0], count: profiles.count)
            for await (index, summary) in group {
                results[index] = summary
            }
            return results
        }
    }

    public func saveActiveProfile(alias rawAlias: String, force: Bool) async throws -> AccountProfileSummary {
        let alias = try AliasValidator.validate(rawAlias)

        if !force, try profileStore.profileExists(provider: .claude, alias: alias) {
            throw AgentSwitchError.profileAlreadyExists(alias)
        }

        guard let activePayload = try await readActiveCredential() else {
            throw AgentSwitchError.noActiveSession(.claude)
        }

        try profileStore.save(activePayload, provider: .claude, alias: alias)

        return AccountProfileSummary(
            provider: .claude,
            alias: alias,
            email: activePayload.email ?? activePayload.displayName,
            planLabel: ClaudeQuotaNormalizer.formatPlanDisplayName(
                subscriptionType: activePayload.claudeAiOauth.subscriptionType,
                rateLimitTier: activePayload.claudeAiOauth.rateLimitTier
            ),
            authMode: activePayload.claudeAiOauth.subscriptionType ?? "oauth",
            isActive: true,
            isExpired: activePayload.claudeAiOauth.isExpired()
        )
    }

    public func addAccount(
        alias rawAlias: String,
        method: AddAccountMethod,
        force: Bool,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> AccountProfileSummary {
        let alias = try AliasValidator.validate(rawAlias)

        if !force, try profileStore.profileExists(provider: .claude, alias: alias) {
            throw AgentSwitchError.profileAlreadyExists(alias)
        }

        let payload: ClaudeProfilePayload
        switch method {
        case .browserOAuth(let signInOptions):
            payload = try await oauthService.authenticateViaBrowser(
                options: signInOptions,
                onPendingSignIn: onPendingSignIn
            )
        case .apiKey:
            throw AgentSwitchError.invalidAPIKey
        }

        try profileStore.save(payload, provider: .claude, alias: alias)

        return AccountProfileSummary(
            provider: .claude,
            alias: alias,
            email: payload.email ?? payload.displayName,
            planLabel: ClaudeQuotaNormalizer.formatPlanDisplayName(
                subscriptionType: payload.claudeAiOauth.subscriptionType,
                rateLimitTier: payload.claudeAiOauth.rateLimitTier
            ),
            authMode: payload.claudeAiOauth.subscriptionType ?? "oauth",
            isActive: false,
            isExpired: payload.claudeAiOauth.isExpired()
        )
    }

    public func switchProfile(alias rawAlias: String) async throws -> SwitchResult {
        let alias = try AliasValidator.validate(rawAlias)

        guard let payload = try profileStore.load(ClaudeProfilePayload.self, provider: .claude, alias: alias) else {
            throw AgentSwitchError.profileNotFound(alias)
        }

        let previous = try? await getActiveSession()

        try await writeActiveCredential(payload)

        return SwitchResult(
            provider: .claude,
            alias: alias,
            previousAlias: previous?.matchedAlias,
            email: payload.email ?? payload.displayName
        )
    }

    public func switchToBest() async throws -> SwitchResult {
        let profiles = try await listProfilesWithQuota()
        guard !profiles.isEmpty else {
            throw AgentSwitchError.noProfilesAvailable(.claude)
        }

        let usable = profiles.filter { ($0.quota?.isUsable ?? false) }
        let sorted = usable.sorted { lhs, rhs in
            let lScore = lhs.quota?.overallScore ?? 0
            let rScore = rhs.quota?.overallScore ?? 0
            if lScore != rScore { return lScore > rScore }
            if lhs.isActive != rhs.isActive { return lhs.isActive && !rhs.isActive }
            return lhs.alias < rhs.alias
        }

        guard let best = sorted.first else {
            throw AgentSwitchError.noProfilesAvailable(.claude)
        }
        return try await switchProfile(alias: best.alias)
    }

    public func deleteProfile(alias rawAlias: String) async throws -> Bool {
        let alias = try AliasValidator.validate(rawAlias)
        return try profileStore.deleteProfile(provider: .claude, alias: alias)
    }

    public func renameProfile(from rawOld: String, to rawNew: String) async throws -> AccountProfileSummary {
        let oldAlias = try AliasValidator.validate(rawOld)
        let newAlias = try AliasValidator.validate(rawNew)

        if oldAlias == newAlias {
            guard let existing = (try await listProfiles()).first(where: { $0.alias == oldAlias }) else {
                throw AgentSwitchError.profileNotFound(oldAlias)
            }
            return existing
        }

        try profileStore.renameProfile(provider: .claude, from: oldAlias, to: newAlias)
        guard let payload = try profileStore.load(ClaudeProfilePayload.self, provider: .claude, alias: newAlias) else {
            throw AgentSwitchError.profileNotFound(newAlias)
        }
        let activePayload = try? await readActiveCredential()
        return AccountProfileSummary(
            provider: .claude,
            alias: newAlias,
            email: payload.email ?? payload.displayName,
            planLabel: ClaudeQuotaNormalizer.formatPlanDisplayName(
                subscriptionType: payload.claudeAiOauth.subscriptionType,
                rateLimitTier: payload.claudeAiOauth.rateLimitTier
            ),
            authMode: payload.claudeAiOauth.subscriptionType ?? "oauth",
            isActive: activePayload.map { isPayloadMatching($0, payload) } ?? false,
            isExpired: payload.claudeAiOauth.isExpired()
        )
    }

    // MARK: - Private Helpers

    private func enrichWithQuota(profile: AccountProfileSummary) async -> AccountProfileSummary {
        guard let payload = try? profileStore.load(ClaudeProfilePayload.self, provider: .claude, alias: profile.alias) else {
            return profile
        }

        do {
            let response = try await usageClient.fetchUsage(payload: payload) { refreshed in
                try? self.profileStore.save(refreshed, provider: .claude, alias: profile.alias)
                if profile.isActive {
                    try? await self.writeActiveCredential(refreshed)
                }
            }
            let quota = ClaudeQuotaNormalizer.normalize(usage: response, payload: payload)
            return AccountProfileSummary(
                provider: .claude,
                alias: profile.alias,
                email: profile.email ?? payload.email ?? payload.displayName,
                planLabel: quota.tierDisplayName,
                authMode: profile.authMode,
                isActive: profile.isActive,
                isExpired: false,
                quota: quota
            )
        } catch {
            return AccountProfileSummary(
                provider: .claude,
                alias: profile.alias,
                email: profile.email,
                planLabel: profile.planLabel,
                authMode: profile.authMode,
                isActive: profile.isActive,
                isExpired: payload.claudeAiOauth.isExpired(),
                quota: AccountQuota(
                    tierId: payload.claudeAiOauth.subscriptionType ?? "oauth",
                    tierDisplayName: profile.planLabel ?? "Claude OAuth",
                    isPaidTier: true,
                    isUsable: false,
                    overallScore: 0,
                    errorMessage: error.localizedDescription
                )
            )
        }
    }

    private func readActiveCredential() async throws -> ClaudeProfilePayload? {
        guard let raw = try await keychain.findGenericPassword(
            service: Self.activeKeychainService,
            account: activeAccountName
        ) else {
            return nil
        }

        guard let data = raw.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauthDict = root["claudeAiOauth"] else {
            return nil
        }

        let oauthData = try JSONSerialization.data(withJSONObject: oauthDict)
        let oauth = try JSONDecoder().decode(ClaudeOAuthData.self, from: oauthData)
        let metadata = readOAuthAccountMetadata()

        return ClaudeProfilePayload(
            claudeAiOauth: oauth,
            email: metadata?.emailAddress,
            displayName: metadata?.displayName,
            organizationUuid: metadata?.organizationUuid,
            accountUuid: metadata?.accountUuid
        )
    }

    private func writeActiveCredential(_ payload: ClaudeProfilePayload) async throws {
        var root: [String: Any] = [:]
        if let existing = try? await keychain.findGenericPassword(
            service: Self.activeKeychainService,
            account: activeAccountName
        ),
           let data = existing.data(using: .utf8),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = dict
        }

        let oauthEncoded = try JSONEncoder().encode(payload.claudeAiOauth)
        let oauthObj = try JSONSerialization.jsonObject(with: oauthEncoded)
        root["claudeAiOauth"] = oauthObj

        let serialized = try JSONSerialization.data(withJSONObject: root)
        guard let jsonString = String(data: serialized, encoding: .utf8) else {
            throw AgentSwitchError.keychainError(message: "Failed to encode Claude Code Keychain JSON.")
        }

        try await keychain.addGenericPassword(
            service: Self.activeKeychainService,
            account: activeAccountName,
            secret: jsonString,
            updateExisting: true
        )
    }

    private func readOAuthAccountMetadata() -> ClaudeOAuthAccountMetadata? {
        guard FileManager.default.fileExists(atPath: claudeJSONURL.path),
              let data = try? Data(contentsOf: claudeJSONURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauthAccount = root["oauthAccount"] else {
            return nil
        }
        guard let subData = try? JSONSerialization.data(withJSONObject: oauthAccount) else {
            return nil
        }
        return try? JSONDecoder().decode(ClaudeOAuthAccountMetadata.self, from: subData)
    }

    private func isPayloadMatching(_ lhs: ClaudeProfilePayload, _ rhs: ClaudeProfilePayload) -> Bool {
        if let lRefresh = lhs.claudeAiOauth.refreshToken, !lRefresh.isEmpty,
           let rRefresh = rhs.claudeAiOauth.refreshToken, !rRefresh.isEmpty {
            return lRefresh == rRefresh
        }
        if let lAcct = lhs.accountUuid, !lAcct.isEmpty,
           let rAcct = rhs.accountUuid, !rAcct.isEmpty {
            return lAcct == rAcct
        }
        if let lEmail = lhs.email, !lEmail.isEmpty,
           let rEmail = rhs.email, !rEmail.isEmpty {
            return lEmail.caseInsensitiveCompare(rEmail) == .orderedSame
        }
        return !lhs.claudeAiOauth.accessToken.isEmpty
            && lhs.claudeAiOauth.accessToken == rhs.claudeAiOauth.accessToken
    }
}
