import Foundation

public final class CodexProvider: AccountProvider, @unchecked Sendable {
    public static let keychainService = "codex-switcher"
    public static let profilePrefix = "codex-profile:"

    public let id: ProviderID = .codex
    public let displayName: String = "Codex"
    public let iconSystemName: String = "terminal"
    public let supportsAPIKey: Bool = true

    private let profileStore: ProfileStoring
    private let authFileURL: URL
    private let transport: HTTPTransport
    private let oauthService: CodexOAuthService
    private let usageClient: CodexUsageClient

    public init(
        profileStore: ProfileStoring = FileProfileStore(),
        authFileURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: CodexOAuthService? = nil,
        usageClient: CodexUsageClient? = nil
    ) {
        self.profileStore = profileStore
        self.authFileURL = authFileURL ?? Self.defaultAuthFileURL()
        self.transport = transport
        let resolvedOAuth = oauthService ?? CodexOAuthService(transport: transport)
        self.oauthService = resolvedOAuth
        self.usageClient = usageClient ?? CodexUsageClient(transport: transport, oauthService: resolvedOAuth)
    }

    public static func defaultAuthFileURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let codexHome = env["CODEX_HOME"], !codexHome.isEmpty {
            return URL(fileURLWithPath: codexHome).appendingPathComponent("auth.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex")
            .appendingPathComponent("auth.json")
    }

    public func getActiveSession() async throws -> ActiveSessionInfo? {
        guard let activePayload = readActiveAuthFile() else {
            return nil
        }

        let identity = activePayload.decodedIdentity
        let profiles = (try? await listProfiles()) ?? []
        let matched = profiles.first(where: { $0.isActive })

        let email = identity.email ?? (activePayload.isAPIKeyMode ? "API Key" : nil)
        return ActiveSessionInfo(
            provider: .codex,
            email: email,
            matchedAlias: matched?.alias,
            authMode: activePayload.auth_mode ?? (activePayload.isAPIKeyMode ? "apikey" : "chatgpt")
        )
    }

    public func listProfiles() async throws -> [AccountProfileSummary] {
        let aliases = try profileStore.listAliases(provider: .codex)
        let activePayload = readActiveAuthFile()

        var summaries: [AccountProfileSummary] = []
        for alias in aliases {
            do {
                guard let payload = try profileStore.load(CodexAuthPayload.self, provider: .codex, alias: alias) else {
                    continue
                }
                let identity = payload.decodedIdentity
                let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false
                let planLabel = payload.isAPIKeyMode
                    ? "API Key"
                    : identity.planType.map { CodexQuotaNormalizer.formatPlanDisplayName($0) }
                let displayEmail = identity.email ?? (payload.isAPIKeyMode ? maskedAPIKey(payload.OPENAI_API_KEY) : nil)

                summaries.append(AccountProfileSummary(
                    provider: .codex,
                    alias: alias,
                    email: displayEmail,
                    planLabel: planLabel,
                    authMode: payload.auth_mode ?? (payload.isAPIKeyMode ? "apikey" : "chatgpt"),
                    isActive: isActive,
                    isExpired: oauthService.isAccessTokenExpired(payload, bufferSeconds: 60),
                    quota: nil
                ))
            } catch {
                summaries.append(AccountProfileSummary(
                    provider: .codex,
                    alias: alias,
                    email: nil,
                    planLabel: nil,
                    authMode: nil,
                    isActive: false,
                    isExpired: true,
                    quota: nil
                ))
            }
        }

        return summaries.sorted { lhs, rhs in
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            return lhs.alias.localizedCompare(rhs.alias) == .orderedAscending
        }
    }

    public func listProfilesWithQuota() async throws -> [AccountProfileSummary] {
        let summaries = try await listProfiles()
        guard !summaries.isEmpty else { return [] }

        var indexedResults: [(Int, AccountProfileSummary)] = []
        await withTaskGroup(of: (Int, AccountProfileSummary).self) { group in
            for (index, summary) in summaries.enumerated() {
                group.addTask {
                    do {
                        let (quota, refreshedEmail) = try await self.fetchQuota(forAlias: summary.alias, isActive: summary.isActive)
                        let updated = AccountProfileSummary(
                            provider: .codex,
                            alias: summary.alias,
                            email: refreshedEmail ?? summary.email,
                            planLabel: quota.tierDisplayName,
                            authMode: summary.authMode,
                            isActive: summary.isActive,
                            isExpired: false,
                            quota: quota
                        )
                        return (index, updated)
                    } catch {
                        let errorQuota = AccountQuota(
                            tierId: "error",
                            tierDisplayName: summary.planLabel ?? "Error",
                            isPaidTier: false,
                            isUsable: false,
                            overallScore: 0,
                            errorMessage: error.localizedDescription
                        )
                        let updated = AccountProfileSummary(
                            provider: .codex,
                            alias: summary.alias,
                            email: summary.email,
                            planLabel: summary.planLabel,
                            authMode: summary.authMode,
                            isActive: summary.isActive,
                            isExpired: summary.isExpired,
                            quota: errorQuota
                        )
                        return (index, updated)
                    }
                }
            }
            for await item in group {
                indexedResults.append(item)
            }
        }

        return indexedResults.sorted { $0.0 < $1.0 }.map(\.1)
    }

    public func saveActiveProfile(alias: String, force: Bool = false) async throws -> AccountProfileSummary {
        let cleanAlias = try AliasValidator.validate(alias)

        if !force, try profileStore.profileExists(provider: .codex, alias: cleanAlias) {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        guard let activePayload = readActiveAuthFile() else {
            throw AgentSwitchError.noActiveSession(.codex)
        }

        try profileStore.save(activePayload, provider: .codex, alias: cleanAlias)

        let identity = activePayload.decodedIdentity
        return AccountProfileSummary(
            provider: .codex,
            alias: cleanAlias,
            email: identity.email ?? (activePayload.isAPIKeyMode ? maskedAPIKey(activePayload.OPENAI_API_KEY) : nil),
            planLabel: activePayload.isAPIKeyMode ? "API Key" : identity.planType.map { CodexQuotaNormalizer.formatPlanDisplayName($0) },
            authMode: activePayload.auth_mode,
            isActive: true,
            isExpired: oauthService.isAccessTokenExpired(activePayload, bufferSeconds: 60)
        )
    }

    public func addAccount(
        alias: String,
        method: AddAccountMethod,
        force: Bool = false,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> AccountProfileSummary {
        let cleanAlias = try AliasValidator.validate(alias)

        if !force, try profileStore.profileExists(provider: .codex, alias: cleanAlias) {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        let payload: CodexAuthPayload
        switch method {
        case .browserOAuth(let signInOptions):
            payload = try await oauthService.authenticateViaBrowser(
                options: signInOptions,
                onPendingSignIn: onPendingSignIn
            )
        case .apiKey(let key):
            payload = try CodexOAuthService.buildAPIKeyPayload(key)
        }

        try profileStore.save(payload, provider: .codex, alias: cleanAlias)

        let identity = payload.decodedIdentity
        return AccountProfileSummary(
            provider: .codex,
            alias: cleanAlias,
            email: identity.email ?? (payload.isAPIKeyMode ? maskedAPIKey(payload.OPENAI_API_KEY) : nil),
            planLabel: payload.isAPIKeyMode ? "API Key" : identity.planType.map { CodexQuotaNormalizer.formatPlanDisplayName($0) },
            authMode: payload.auth_mode,
            isActive: false,
            isExpired: false
        )
    }

    public func switchProfile(alias: String) async throws -> SwitchResult {
        let cleanAlias = try AliasValidator.validate(alias)

        guard let payload = try profileStore.load(CodexAuthPayload.self, provider: .codex, alias: cleanAlias) else {
            throw AgentSwitchError.profileNotFound(cleanAlias)
        }

        let previousAlias = (try? await getActiveSession())?.matchedAlias
        let authData = try payload.encodeAuthJSON()
        try AtomicFileWriter.writeAtomic(authData, to: authFileURL, permissions: 0o600)

        let identity = payload.decodedIdentity
        return SwitchResult(
            provider: .codex,
            alias: cleanAlias,
            previousAlias: previousAlias,
            email: identity.email ?? (payload.isAPIKeyMode ? "API Key" : nil)
        )
    }

    public func switchToBest() async throws -> SwitchResult {
        let profiles = try await listProfilesWithQuota()
        guard !profiles.isEmpty else {
            throw AgentSwitchError.noProfilesAvailable(.codex)
        }
        guard let best = ProfileScorer.findBest(in: profiles.filter { $0.quota?.errorMessage == nil }) ?? ProfileScorer.findBest(in: profiles) else {
            throw AgentSwitchError.noProfilesAvailable(.codex)
        }
        return try await switchProfile(alias: best.alias)
    }

    public func deleteProfile(alias: String) async throws -> Bool {
        let cleanAlias = try AliasValidator.validate(alias)
        return try profileStore.deleteProfile(provider: .codex, alias: cleanAlias)
    }

    public func renameProfile(from oldAlias: String, to newAlias: String) async throws -> AccountProfileSummary {
        let cleanOld = try AliasValidator.validate(oldAlias)
        let cleanNew = try AliasValidator.validate(newAlias)
        if cleanOld == cleanNew {
            guard let existing = (try await listProfiles()).first(where: { $0.alias == cleanOld }) else {
                throw AgentSwitchError.profileNotFound(cleanOld)
            }
            return existing
        }

        try profileStore.renameProfile(provider: .codex, from: cleanOld, to: cleanNew)
        guard let payload = try profileStore.load(CodexAuthPayload.self, provider: .codex, alias: cleanNew) else {
            throw AgentSwitchError.profileNotFound(cleanNew)
        }
        let identity = payload.decodedIdentity
        let activePayload = readActiveAuthFile()
        let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false

        return AccountProfileSummary(
            provider: .codex,
            alias: cleanNew,
            email: identity.email ?? (payload.isAPIKeyMode ? maskedAPIKey(payload.OPENAI_API_KEY) : nil),
            planLabel: payload.isAPIKeyMode ? "API Key" : identity.planType.map { CodexQuotaNormalizer.formatPlanDisplayName($0) },
            authMode: payload.auth_mode,
            isActive: isActive,
            isExpired: oauthService.isAccessTokenExpired(payload, bufferSeconds: 60)
        )
    }

    private func fetchQuota(forAlias alias: String, isActive: Bool) async throws -> (AccountQuota, String?) {
        guard let payload = try profileStore.load(CodexAuthPayload.self, provider: .codex, alias: alias) else {
            throw AgentSwitchError.profileNotFound(alias)
        }

        if payload.isAPIKeyMode {
            return (CodexQuotaNormalizer.apiKeyQuota(), maskedAPIKey(payload.OPENAI_API_KEY))
        }

        let identity = payload.decodedIdentity
        let usage = try await usageClient.fetchUsage(payload: payload) { refreshedPayload in
            // Persist rotated OpenAI refresh_token back to profile store (and auth.json if active).
            try? self.profileStore.save(refreshedPayload, provider: .codex, alias: alias)
            if isActive, let authData = try? refreshedPayload.encodeAuthJSON() {
                try? AtomicFileWriter.writeAtomic(authData, to: self.authFileURL, permissions: 0o600)
            }
        }

        let quota = CodexQuotaNormalizer.normalize(usage: usage, fallbackPlan: identity.planType)
        return (quota, usage.email ?? identity.email)
    }

    private func readActiveAuthFile() -> CodexAuthPayload? {
        guard let data = try? Data(contentsOf: authFileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(CodexAuthPayload.self, from: data)
    }

    private func isPayloadMatching(_ active: CodexAuthPayload, _ candidate: CodexAuthPayload) -> Bool {
        if let activeKey = active.OPENAI_API_KEY, !activeKey.isEmpty,
           let candKey = candidate.OPENAI_API_KEY, !candKey.isEmpty,
           active.isAPIKeyMode && candidate.isAPIKeyMode {
            return activeKey == candKey
        }

        if let rA = active.tokens?.refresh_token, !rA.isEmpty,
           let rB = candidate.tokens?.refresh_token, !rB.isEmpty,
           rA == rB {
            return true
        }

        let idA = active.decodedIdentity
        let idB = candidate.decodedIdentity
        if let accA = idA.accountId, let accB = idB.accountId, !accA.isEmpty, accA == accB {
            if let emailA = idA.email, let emailB = idB.email {
                return emailA == emailB
            }
            return true
        }

        if let accessA = active.tokens?.access_token, !accessA.isEmpty,
           let accessB = candidate.tokens?.access_token, !accessB.isEmpty {
            return accessA == accessB
        }

        return false
    }

    private func maskedAPIKey(_ key: String?) -> String? {
        guard let key, key.count >= 8 else { return key }
        return "\(key.prefix(7))…\(key.suffix(4))"
    }
}
