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
    private let fallbackFileURL: URL
    private let cliTokenFileURL: URL?
    private let transport: HTTPTransport
    private let oauthService: AntigravityOAuthService
    private let usageRunner: AgyUsageRunning

    public init(
        keychain: KeychainServicing = MacKeychainService(),
        fallbackFileURL: URL? = nil,
        cliTokenFileURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: AntigravityOAuthService? = nil,
        usageRunner: AgyUsageRunning = LocalAgyCLIUsageRunner()
    ) {
        self.keychain = keychain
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
        guard let raw = try await keychain.findGenericPassword(
            service: Self.keychainService,
            account: Self.primaryAccount
        ) else {
            return nil
        }

        let payload = try KeyringCodec.decode(raw, as: AntigravityPayload.self)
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
        let accounts = try await keychain.listAccounts(
            service: Self.keychainService,
            prefix: Self.profilePrefix
        )

        let activePayload: AntigravityPayload?
        if let rawActive = try await keychain.findGenericPassword(
            service: Self.keychainService,
            account: Self.primaryAccount
        ) {
            activePayload = try? KeyringCodec.decode(rawActive, as: AntigravityPayload.self)
        } else {
            activePayload = nil
        }

        var summaries: [AccountProfileSummary] = []
        for account in accounts {
            guard account.hasPrefix(Self.profilePrefix) else { continue }
            let alias = String(account.dropFirst(Self.profilePrefix.count))
            guard let secret = try await keychain.findGenericPassword(
                service: Self.keychainService,
                account: account
            ) else { continue }

            do {
                let payload = try KeyringCodec.decode(secret, as: AntigravityPayload.self)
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
        let account = "\(Self.profilePrefix)\(cleanAlias)"

        if !force, try await keychain.findGenericPassword(service: Self.keychainService, account: account) != nil {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        guard let rawActive = try await keychain.findGenericPassword(
            service: Self.keychainService,
            account: Self.primaryAccount
        ) else {
            throw AgentSwitchError.noActiveSession(.antigravity)
        }

        let payload = try KeyringCodec.decode(rawActive, as: AntigravityPayload.self)
        let encoded = try KeyringCodec.encode(payload)
        try await keychain.addGenericPassword(
            service: Self.keychainService,
            account: account,
            secret: encoded,
            updateExisting: true
        )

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
        let account = "\(Self.profilePrefix)\(cleanAlias)"
        if !force, try await keychain.findGenericPassword(service: Self.keychainService, account: account) != nil {
            throw AgentSwitchError.profileAlreadyExists(cleanAlias)
        }

        let payload = try await oauthService.authenticateViaBrowser(
            options: signInOptions,
            onPendingSignIn: onPendingSignIn
        )
        let encoded = try KeyringCodec.encode(payload)
        try await keychain.addGenericPassword(
            service: Self.keychainService,
            account: account,
            secret: encoded,
            updateExisting: true
        )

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
        let account = "\(Self.profilePrefix)\(cleanAlias)"
        guard let secret = try await keychain.findGenericPassword(
            service: Self.keychainService,
            account: account
        ) else {
            throw AgentSwitchError.profileNotFound(cleanAlias)
        }

        let previousAlias = (try? await getActiveSession())?.matchedAlias
        var payload = try KeyringCodec.decode(secret, as: AntigravityPayload.self)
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
        return try await keychain.deleteGenericPassword(
            service: Self.keychainService,
            account: "\(Self.profilePrefix)\(cleanAlias)"
        )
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

        let oldAccount = "\(Self.profilePrefix)\(cleanOld)"
        let newAccount = "\(Self.profilePrefix)\(cleanNew)"

        guard let secret = try await keychain.findGenericPassword(service: Self.keychainService, account: oldAccount) else {
            throw AgentSwitchError.profileNotFound(cleanOld)
        }
        if try await keychain.findGenericPassword(service: Self.keychainService, account: newAccount) != nil {
            throw AgentSwitchError.profileAlreadyExists(cleanNew)
        }

        try await keychain.addGenericPassword(
            service: Self.keychainService,
            account: newAccount,
            secret: secret,
            updateExisting: true
        )
        _ = try await keychain.deleteGenericPassword(service: Self.keychainService, account: oldAccount)

        let payload = try KeyringCodec.decode(secret, as: AntigravityPayload.self)
        let activeSession = try? await getActiveSession()
        let isActive = activeSession?.email == payload.id_token_email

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
        let account = "\(Self.profilePrefix)\(alias)"
        guard let secret = try await keychain.findGenericPassword(service: Self.keychainService, account: account) else {
            throw AgentSwitchError.profileNotFound(alias)
        }

        var payload = try KeyringCodec.decode(secret, as: AntigravityPayload.self)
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
