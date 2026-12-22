import Foundation

public final class AntigravityProvider: AccountProvider, @unchecked Sendable {
    public static let keychainService = "gemini"
    public static let primaryAccount = "antigravity"
    public static let profilePrefix = "antigravity-profile:"

    public let id: ProviderID = .antigravity
    public let displayName: String = "Antigravity"
    public let iconSystemName: String = "sparkles"
    public let supportsAPIKey: Bool = false

    private let keychain: KeychainServicing
    private let profileStore: ProfileStoring
    private let fallbackFileURL: URL
    private let cliTokenFileURL: URL?
    private let transport: HTTPTransport
    private let oauthService: AntigravityOAuthService
    private let usageRunner: AgyUsageRunning

    public init(
        keychain: KeychainServicing = MacKeychainService(),
        profileStore: ProfileStoring = FileProfileStore(),
        fallbackFileURL: URL? = nil,
        cliTokenFileURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: AntigravityOAuthService? = nil,
        usageRunner: AgyUsageRunning = LocalAgyCLIUsageRunner()
    ) {
        self.keychain = keychain
        self.profileStore = profileStore
        self.fallbackFileURL = fallbackFileURL ?? Self.defaultFallbackFileURL()
        self.cliTokenFileURL = cliTokenFileURL ?? (fallbackFileURL == nil ? Self.defaultCLITokenFileURL() : nil)
        self.transport = transport
        self.oauthService = oauthService ?? AntigravityOAuthService(transport: transport)
        self.usageRunner = usageRunner
    }

    public static func defaultFallbackFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .appendingPathComponent("jetski-standalone-oauth-token")
    }

    public static func defaultCLITokenFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini")
            .appendingPathComponent("antigravity-cli")
            .appendingPathComponent("antigravity-oauth-token")
    }

    public func getActiveSession() async throws -> ActiveSessionInfo? {
        guard let payload = await readActivePayload() else {
            return nil
        }

        let profiles = (try? await listProfiles()) ?? []
        let matched = profiles.first(where: { $0.isActive })

        return ActiveSessionInfo(
            provider: .antigravity,
            email: payload.id_token_email,
            matchedAlias: matched?.alias,
            authMode: payload.auth_method ?? "oauth"
        )
    }

    public func listProfiles() async throws -> [AccountProfileSummary] {
        let aliases = try profileStore.listAliases(provider: .antigravity)
        let activePayload = await readActivePayload()

        var summaries: [AccountProfileSummary] = []
        for alias in aliases {
            do {
                guard let payload = try profileStore.load(AntigravityPayload.self, provider: .antigravity, alias: alias) else {
                    continue
                }
                let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false
                summaries.append(AccountProfileSummary(
                    provider: .antigravity,
                    alias: alias,
                    email: payload.id_token_email,
                    planLabel: nil,
                    authMode: payload.auth_method ?? "oauth",
                    isActive: isActive,
                    isExpired: oauthService.isTokenExpired(payload.token, bufferSeconds: 300),
                    quota: nil
                ))
            } catch {
                summaries.append(AccountProfileSummary(
                    provider: .antigravity,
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
                        let quota = try await self.fetchQuota(forAlias: summary.alias)
                        let updated = AccountProfileSummary(
                            provider: .antigravity,
                            alias: summary.alias,
                            email: summary.email,
                            planLabel: quota.tierDisplayName,
                            authMode: summary.authMode,
                            isActive: summary.isActive,
                            isExpired: summary.isExpired,
                            quota: quota
                        )
                        return (index, updated)
                    } catch {
                        let errorQuota = AccountQuota(
                            tierId: "error",
                            tierDisplayName: "Error",
                            isPaidTier: false,
                            isUsable: false,
                            overallScore: 0,
                            errorMessage: error.localizedDescription
                        )
                        let updated = AccountProfileSummary(
                            provider: .antigravity,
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

        if !force, try profileStore.profileExists(provider: .antigravity, alias: cleanAlias) {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        guard let payload = await readActivePayload() else {
            throw AgentSwitchError.noActiveSession(.antigravity)
        }

        try profileStore.save(payload, provider: .antigravity, alias: cleanAlias)

        return AccountProfileSummary(
            provider: .antigravity,
            alias: cleanAlias,
            email: payload.id_token_email,
            planLabel: nil,
            authMode: payload.auth_method ?? "oauth",
            isActive: true,
            isExpired: oauthService.isTokenExpired(payload.token, bufferSeconds: 300),
            quota: nil
        )
    }

    public func addAccount(
        alias: String,
        method: AddAccountMethod,
        force: Bool = false,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> AccountProfileSummary {
        guard case .browserOAuth(let signInOptions) = method else {
            throw AgentSwitchError.unsupportedMethod("Antigravity only supports Google Browser Sign-In.")
        }

        let cleanAlias = try AliasValidator.validate(alias)
        if !force, try profileStore.profileExists(provider: .antigravity, alias: cleanAlias) {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        let payload = try await oauthService.authenticateViaBrowser(
            options: signInOptions,
            onPendingSignIn: onPendingSignIn
        )
        try profileStore.save(payload, provider: .antigravity, alias: cleanAlias)

        return AccountProfileSummary(
            provider: .antigravity,
            alias: cleanAlias,
            email: payload.id_token_email,
            planLabel: nil,
            authMode: payload.auth_method ?? "oauth",
            isActive: false,
            isExpired: false,
            quota: nil
        )
    }

    public func switchProfile(alias: String) async throws -> SwitchResult {
        let cleanAlias = try AliasValidator.validate(alias)
        guard var payload = try profileStore.load(AntigravityPayload.self, provider: .antigravity, alias: cleanAlias) else {
            throw AgentSwitchError.profileNotFound(cleanAlias)
        }

        let previousAlias = (try? await getActiveSession())?.matchedAlias
        if payload.auth_method == nil || payload.auth_method == "oauth" {
            payload.auth_method = "consumer"
        }
        let encoded = try KeyringCodec.encode(payload)

        try await keychain.addGenericPassword(
            service: Self.keychainService,
            account: Self.primaryAccount,
            secret: encoded,
            updateExisting: true
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        let fallbackData = try encoder.encode(payload)
        try AtomicFileWriter.writeAtomic(fallbackData, to: fallbackFileURL, permissions: 0o600)
        if let cliTokenFileURL {
            try AtomicFileWriter.writeAtomic(fallbackData, to: cliTokenFileURL, permissions: 0o600)
        }

        return SwitchResult(
            provider: .antigravity,
            alias: cleanAlias,
            previousAlias: previousAlias,
            email: payload.id_token_email
        )
    }

    public func switchToBest() async throws -> SwitchResult {
        let profiles = try await listProfilesWithQuota()
        guard !profiles.isEmpty else {
            throw AgentSwitchError.noProfilesAvailable(.antigravity)
        }
        guard let best = ProfileScorer.findBest(in: profiles.filter { $0.quota?.errorMessage == nil }) ?? ProfileScorer.findBest(in: profiles) else {
            throw AgentSwitchError.noProfilesAvailable(.antigravity)
        }
        return try await switchProfile(alias: best.alias)
    }

    public func deleteProfile(alias: String) async throws -> Bool {
        let cleanAlias = try AliasValidator.validate(alias)
        return try profileStore.deleteProfile(provider: .antigravity, alias: cleanAlias)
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

        try profileStore.renameProfile(provider: .antigravity, from: cleanOld, to: cleanNew)
        guard let payload = try profileStore.load(AntigravityPayload.self, provider: .antigravity, alias: cleanNew) else {
            throw AgentSwitchError.profileNotFound(cleanNew)
        }
        let activePayload = await readActivePayload()
        let isActive = activePayload.map { isPayloadMatching($0, payload) } ?? false

        return AccountProfileSummary(
            provider: .antigravity,
            alias: cleanNew,
            email: payload.id_token_email,
            planLabel: nil,
            authMode: payload.auth_method ?? "oauth",
            isActive: isActive,
            isExpired: oauthService.isTokenExpired(payload.token, bufferSeconds: 300)
        )
    }

    private func fetchQuota(forAlias alias: String) async throws -> AccountQuota {
        guard var payload = try profileStore.load(AntigravityPayload.self, provider: .antigravity, alias: alias) else {
            throw AgentSwitchError.profileNotFound(alias)
        }

        if let fresh = try? await oauthService.ensureFreshPayload(payload, bufferSeconds: 60) {
            payload = fresh
        }

        let resolvedPayload = payload
        let client = CloudCodeClient(
            token: resolvedPayload.token,
            transport: transport,
            oauthService: oauthService
        )

        async let cliUsageTask = try? usageRunner.fetchUsage(for: resolvedPayload)
        async let loadTask = try? client.loadCodeAssist()

        let cliUsage = await cliUsageTask
        let loadResp = await loadTask

        if let cliUsage, let groups = cliUsage.groups, !groups.isEmpty {
            return AntigravityQuotaNormalizer.normalizeFromCLIUsage(
                usageData: cliUsage,
                loadCodeAssist: loadResp
            )
        }

        let resolvedLoad: LoadCodeAssistResponse
        if let loadResp {
            resolvedLoad = loadResp
        } else {
            resolvedLoad = try await client.loadCodeAssist()
        }

        var summaryResp: RetrieveUserQuotaSummaryResponse?
        var quotaResp: RetrieveUserQuotaResponse?

        if let project = resolvedLoad.cloudaicompanionProject?.trimmingCharacters(in: .whitespacesAndNewlines),
           !project.isEmpty {
            async let s = try? client.retrieveUserQuotaSummary(project: project)
            async let q = try? client.retrieveUserQuota(project: project)
            summaryResp = await s
            quotaResp = await q
        }

        return AntigravityQuotaNormalizer.normalize(
            loadCodeAssist: resolvedLoad,
            quotaSummary: summaryResp,
            userQuota: quotaResp
        )
    }

    private func readActivePayload() async -> AntigravityPayload? {
        if let raw = try? await keychain.findGenericPassword(
            service: Self.keychainService,
            account: Self.primaryAccount
        ),
           let payload = try? KeyringCodec.decode(raw, as: AntigravityPayload.self) {
            return payload
        }

        let candidates = [cliTokenFileURL, fallbackFileURL].compactMap { $0 }
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let raw = String(data: data, encoding: .utf8),
               let payload = try? KeyringCodec.decode(raw, as: AntigravityPayload.self) {
                return payload
            }
        }
        return nil
    }

    private func isPayloadMatching(_ a: AntigravityPayload, _ b: AntigravityPayload) -> Bool {
        if !a.token.refresh_token.isEmpty, a.token.refresh_token == b.token.refresh_token {
            return true
        }
        if !a.token.access_token.isEmpty, a.token.access_token == b.token.access_token {
            return true
        }
        if let emailA = a.id_token_email, let emailB = b.id_token_email, !emailA.isEmpty, emailA == emailB {
            return true
        }
        return false
    }
}
