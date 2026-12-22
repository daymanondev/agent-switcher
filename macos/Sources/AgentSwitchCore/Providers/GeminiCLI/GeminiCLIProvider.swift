import Foundation

public final class GeminiCLIProvider: AccountProvider, @unchecked Sendable {
    public static let keychainService = "gemini-cli-switcher"
    public static let profilePrefix = "gemini-cli-profile:"

    public let id: ProviderID = .gemini
    public let displayName: String = "Gemini CLI"
    public let iconSystemName: String = "diamond"
    public let supportsAPIKey: Bool = false

    private let profileStore: ProfileStoring
    private let oauthCredsURL: URL
    private let googleAccountsURL: URL
    private let transport: HTTPTransport
    private let oauthService: GeminiCLIOAuthService
    private let usageClient: GeminiCLIUsageClient

    public init(
        profileStore: ProfileStoring = FileProfileStore(),
        oauthCredsURL: URL? = nil,
        googleAccountsURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: GeminiCLIOAuthService? = nil,
        usageClient: GeminiCLIUsageClient? = nil
    ) {
        let geminiDir = Self.defaultGeminiDirectoryURL()
        self.profileStore = profileStore
        self.oauthCredsURL = oauthCredsURL ?? geminiDir.appendingPathComponent("oauth_creds.json")
        self.googleAccountsURL = googleAccountsURL ?? geminiDir.appendingPathComponent("google_accounts.json")
        self.transport = transport
        let resolvedOAuth = oauthService ?? GeminiCLIOAuthService(transport: transport)
        self.oauthService = resolvedOAuth
        self.usageClient = usageClient ?? GeminiCLIUsageClient(transport: transport, oauthService: resolvedOAuth)
    }

    public static func defaultGeminiDirectoryURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    }

    public func getActiveSession() async throws -> ActiveSessionInfo? {
        guard let activePayload = readActivePayload() else {
            return nil
        }

        let profiles = (try? await listProfiles()) ?? []
        let matched = profiles.first(where: { $0.isActive })

        return ActiveSessionInfo(
            provider: .gemini,
            email: activePayload.resolvedEmail,
            matchedAlias: matched?.alias,
            authMode: "oauth"
        )
    }

    public func listProfiles() async throws -> [AccountProfileSummary] {
        let aliases = try profileStore.listAliases(provider: .gemini)
        let activePayload = readActivePayload()

        var summaries: [AccountProfileSummary] = []
        for alias in aliases {
            do {
                guard let payload = try profileStore.load(GeminiCLIProfilePayload.self, provider: .gemini, alias: alias) else {
                    continue
                }
                let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false

                summaries.append(AccountProfileSummary(
                    provider: .gemini,
                    alias: alias,
                    email: payload.resolvedEmail,
                    planLabel: "Google OAuth",
                    authMode: "oauth",
                    isActive: isActive,
                    isExpired: payload.creds.isExpired(),
                    quota: nil
                ))
            } catch {
                summaries.append(AccountProfileSummary(
                    provider: .gemini,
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

        if !force, try profileStore.profileExists(provider: .gemini, alias: alias) {
            throw AgentSwitchError.profileAlreadyExists(alias)
        }

        guard let activePayload = readActivePayload() else {
            throw AgentSwitchError.noActiveSession(.gemini)
        }

        try profileStore.save(activePayload, provider: .gemini, alias: alias)

        return AccountProfileSummary(
            provider: .gemini,
            alias: alias,
            email: activePayload.resolvedEmail,
            planLabel: "Google OAuth",
            authMode: "oauth",
            isActive: true,
            isExpired: activePayload.creds.isExpired()
        )
    }

    public func addAccount(
        alias rawAlias: String,
        method: AddAccountMethod,
        force: Bool,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> AccountProfileSummary {
        let alias = try AliasValidator.validate(rawAlias)

        if !force, try profileStore.profileExists(provider: .gemini, alias: alias) {
            throw AgentSwitchError.profileAlreadyExists(alias)
        }

        let payload: GeminiCLIProfilePayload
        switch method {
        case .browserOAuth(let signInOptions):
            payload = try await oauthService.authenticateViaBrowser(
                options: signInOptions,
                onPendingSignIn: onPendingSignIn
            )
        case .apiKey:
            throw AgentSwitchError.invalidAPIKey
        }

        try profileStore.save(payload, provider: .gemini, alias: alias)

        return AccountProfileSummary(
            provider: .gemini,
            alias: alias,
            email: payload.resolvedEmail,
            planLabel: "Google OAuth",
            authMode: "oauth",
            isActive: false,
            isExpired: payload.creds.isExpired()
        )
    }

    public func switchProfile(alias rawAlias: String) async throws -> SwitchResult {
        let alias = try AliasValidator.validate(rawAlias)

        guard let payload = try profileStore.load(GeminiCLIProfilePayload.self, provider: .gemini, alias: alias) else {
            throw AgentSwitchError.profileNotFound(alias)
        }

        let previous = try? await getActiveSession()

        try writeActivePayload(payload)

        return SwitchResult(
            provider: .gemini,
            alias: alias,
            previousAlias: previous?.matchedAlias,
            email: payload.resolvedEmail
        )
    }

    public func switchToBest() async throws -> SwitchResult {
        let profiles = try await listProfilesWithQuota()
        guard !profiles.isEmpty else {
            throw AgentSwitchError.noProfilesAvailable(.gemini)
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
            throw AgentSwitchError.noProfilesAvailable(.gemini)
        }
        return try await switchProfile(alias: best.alias)
    }

    public func deleteProfile(alias rawAlias: String) async throws -> Bool {
        let alias = try AliasValidator.validate(rawAlias)
        return try profileStore.deleteProfile(provider: .gemini, alias: alias)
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

        try profileStore.renameProfile(provider: .gemini, from: oldAlias, to: newAlias)
        guard let payload = try profileStore.load(GeminiCLIProfilePayload.self, provider: .gemini, alias: newAlias) else {
            throw AgentSwitchError.profileNotFound(newAlias)
        }
        let activePayload = readActivePayload()
        return AccountProfileSummary(
            provider: .gemini,
            alias: newAlias,
            email: payload.resolvedEmail,
            planLabel: "Google OAuth",
            authMode: "oauth",
            isActive: activePayload.map { isPayloadMatching($0, payload) } ?? false,
            isExpired: payload.creds.isExpired()
        )
    }

    // MARK: - Private Helpers

    private func enrichWithQuota(profile: AccountProfileSummary) async -> AccountProfileSummary {
        guard let payload = try? profileStore.load(GeminiCLIProfilePayload.self, provider: .gemini, alias: profile.alias) else {
            return profile
        }

        do {
            let quota = try await usageClient.fetchQuota(payload: payload) { refreshed in
                try? self.profileStore.save(refreshed, provider: .gemini, alias: profile.alias)
                if profile.isActive {
                    try? self.writeActivePayload(refreshed)
                }
            }

            return AccountProfileSummary(
                provider: .gemini,
                alias: profile.alias,
                email: profile.email ?? payload.resolvedEmail,
                planLabel: quota.tierDisplayName,
                authMode: profile.authMode,
                isActive: profile.isActive,
                isExpired: false,
                quota: quota
            )
        } catch {
            return AccountProfileSummary(
                provider: .gemini,
                alias: profile.alias,
                email: profile.email,
                planLabel: profile.planLabel,
                authMode: profile.authMode,
                isActive: profile.isActive,
                isExpired: payload.creds.isExpired(),
                quota: AccountQuota(
                    tierId: "unknown",
                    tierDisplayName: profile.planLabel ?? "Google OAuth",
                    isPaidTier: false,
                    isUsable: false,
                    overallScore: 0,
                    errorMessage: error.localizedDescription
                )
            )
        }
    }

    private func readActivePayload() -> GeminiCLIProfilePayload? {
        guard FileManager.default.fileExists(atPath: oauthCredsURL.path),
              let data = try? Data(contentsOf: oauthCredsURL),
              let creds = try? JSONDecoder().decode(GeminiCLIOAuthCreds.self, from: data) else {
            return nil
        }

        var email = creds.decodedEmail
        if email == nil,
           let acctData = try? Data(contentsOf: googleAccountsURL),
           let accounts = try? JSONDecoder().decode(GeminiGoogleAccountsFile.self, from: acctData),
           let active = accounts.active, !active.isEmpty {
            email = active
        }

        return GeminiCLIProfilePayload(creds: creds, email: email)
    }

    private func writeActivePayload(_ payload: GeminiCLIProfilePayload) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let credsData = try encoder.encode(payload.creds)
        try AtomicFileWriter.writeAtomic(credsData, to: oauthCredsURL)

        if let nextEmail = payload.resolvedEmail, !nextEmail.isEmpty {
            var accounts = GeminiGoogleAccountsFile(active: nextEmail, old: [])
            if let existingData = try? Data(contentsOf: googleAccountsURL),
               let existing = try? JSONDecoder().decode(GeminiGoogleAccountsFile.self, from: existingData) {
                var oldList = existing.old ?? []
                if let prevActive = existing.active,
                   !prevActive.isEmpty,
                   prevActive != nextEmail,
                   !oldList.contains(prevActive) {
                    oldList.append(prevActive)
                }
                oldList.removeAll { $0 == nextEmail }
                accounts = GeminiGoogleAccountsFile(active: nextEmail, old: oldList)
            }
            let acctData = try encoder.encode(accounts)
            try AtomicFileWriter.writeAtomic(acctData, to: googleAccountsURL)
        }
    }

    private func isPayloadMatching(_ lhs: GeminiCLIProfilePayload, _ rhs: GeminiCLIProfilePayload) -> Bool {
        if let lRefresh = lhs.refresh_token, !lRefresh.isEmpty,
           let rRefresh = rhs.refresh_token, !rRefresh.isEmpty {
            return lRefresh == rRefresh
        }
        if let lEmail = lhs.resolvedEmail, !lEmail.isEmpty,
           let rEmail = rhs.resolvedEmail, !rEmail.isEmpty {
            return lEmail.caseInsensitiveCompare(rEmail) == .orderedSame
        }
        return !lhs.access_token.isEmpty && lhs.access_token == rhs.access_token
    }
}
