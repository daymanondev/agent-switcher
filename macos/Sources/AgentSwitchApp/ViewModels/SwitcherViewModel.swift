import Foundation
import AgentSwitchCore

public struct BannerNotification: Equatable {
    public enum Kind {
        case success
        case info
        case error
    }

    public let kind: Kind
    public let message: String
}

/// An add-account flow in progress. Kept in the view model so the Add Account sheet can be
/// restored when the popover closes while a sign-in is still pending (e.g. while a login link is
/// being relayed through chat, or while the browser is in front).
public struct AddAccountRequest: Equatable, Sendable {
    public let provider: ProviderID
    public let alias: String
    public let method: AddAccountMethod
    public let force: Bool
}

@MainActor
public final class SwitcherViewModel: ObservableObject {
    private static let defaultProviderKey = "AgentSwitch.DefaultProvider"

    @Published public var selectedProvider: ProviderID {
        didSet {
            if oldValue != selectedProvider {
                errorMessage = nil
                Task {
                    await loadProvider(selectedProvider, fetchQuota: true)
                }
            }
        }
    }

    @Published public var defaultStartupProvider: ProviderID {
        didSet {
            UserDefaults.standard.set(defaultStartupProvider.rawValue, forKey: Self.defaultProviderKey)
        }
    }

    @Published public private(set) var profilesByProvider: [ProviderID: [AccountProfileSummary]] = [:]
    @Published public private(set) var activeSessionByProvider: [ProviderID: ActiveSessionInfo] = [:]
    @Published public private(set) var lastRefreshedByProvider: [ProviderID: Date] = [:]
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var isPerformingAction: Bool = false
    @Published public var banner: BannerNotification?
    @Published public var errorMessage: String?
    @Published public private(set) var pendingAddAccount: AddAccountRequest?
    /// In-progress browser sign-in (login link + relay handle); nil once it is answered or ends.
    @Published public private(set) var pendingSignIn: PendingBrowserSignIn?
    /// Last failure of an add-account flow, shown in the Add Account sheet.
    @Published public var addAccountError: String?

    private let registry: ProviderRegistry
    private let transferService: CredentialTransferService
    private var activeOAuthTask: Task<AccountProfileSummary, Error>?

    public init(
        registry: ProviderRegistry = ProviderRegistry(),
        transferService: CredentialTransferService = CredentialTransferService()
    ) {
        self.registry = registry
        self.transferService = transferService
        let savedRaw = UserDefaults.standard.string(forKey: Self.defaultProviderKey)
        let startup = savedRaw.flatMap(ProviderID.init(rawValue:)) ?? .antigravity
        self.defaultStartupProvider = startup
        self.selectedProvider = startup
    }

    public var currentProfiles: [AccountProfileSummary] {
        profilesByProvider[selectedProvider] ?? []
    }

    public var currentActiveSession: ActiveSessionInfo? {
        activeSessionByProvider[selectedProvider]
    }

    public var currentLastRefreshed: Date? {
        lastRefreshedByProvider[selectedProvider]
    }

    public var currentProvider: any AccountProvider {
        registry.provider(for: selectedProvider)
    }

    public func provider(for id: ProviderID) -> any AccountProvider {
        registry.provider(for: id)
    }

    public func refreshCurrentProvider() async {
        await loadProvider(selectedProvider, fetchQuota: true)
    }

    public func refreshAllProvidersMetadataOnly() async {
        for pid in ProviderID.allCases {
            await loadProvider(pid, fetchQuota: false)
        }
    }

    public func loadProvider(_ providerID: ProviderID, fetchQuota: Bool) async {
        let provider = registry.provider(for: providerID)
        isLoading = true
        errorMessage = nil

        do {
            async let activeTask = provider.getActiveSession()
            let profiles: [AccountProfileSummary]
            if fetchQuota {
                profiles = try await provider.listProfilesWithQuota()
                lastRefreshedByProvider[providerID] = Date()
            } else {
                profiles = try await provider.listProfiles()
            }
            let active = try await activeTask

            profilesByProvider[providerID] = profiles
            activeSessionByProvider[providerID] = active
        } catch {
            errorMessage = error.localizedDescription
        }

        isLoading = false
    }

    public func switchProfile(providerID: ProviderID? = nil, alias: String) async {
        let targetID = providerID ?? selectedProvider
        let provider = registry.provider(for: targetID)
        isPerformingAction = true
        errorMessage = nil

        do {
            let result = try await provider.switchProfile(alias: alias)
            await loadProvider(targetID, fetchQuota: true)
            let detail = result.email.map { " (\($0))" } ?? ""
            showBanner(
                kind: .success,
                message: "Switched \(targetID.displayName) to \(result.alias)\(detail). New \(targetID.cliName) sessions will use this account."
            )
        } catch {
            errorMessage = error.localizedDescription
        }

        isPerformingAction = false
    }

    public func switchToBest() async {
        let targetID = selectedProvider
        let provider = registry.provider(for: targetID)
        isPerformingAction = true
        errorMessage = nil

        do {
            let result = try await provider.switchToBest()
            await loadProvider(targetID, fetchQuota: true)
            if result.previousAlias == result.alias {
                showBanner(
                    kind: .info,
                    message: "\(result.alias) already has the best available \(targetID.displayName) quota."
                )
            } else {
                showBanner(
                    kind: .success,
                    message: "Switched to best account: \(result.alias). New \(targetID.cliName) sessions will use this account."
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        isPerformingAction = false
    }

    public func saveActiveProfile(alias: String, force: Bool) async throws {
        let targetID = selectedProvider
        let provider = registry.provider(for: targetID)
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }

        let saved = try await provider.saveActiveProfile(alias: alias, force: force)
        await loadProvider(targetID, fetchQuota: true)
        showBanner(kind: .success, message: "Saved active \(targetID.displayName) session as \"\(saved.alias)\".")
    }

    /// Runs an add-account flow to completion. Failures land in `addAccountError` instead of
    /// throwing, so they still show if the sheet was closed and reopened while the flow ran.
    public func addAccount(alias: String, method: AddAccountMethod, force: Bool) async {
        guard pendingAddAccount == nil else { return }
        let targetID = selectedProvider
        let provider = registry.provider(for: targetID)
        isPerformingAction = true
        errorMessage = nil
        addAccountError = nil
        let request = AddAccountRequest(provider: targetID, alias: alias, method: method, force: force)
        pendingAddAccount = request

        let task = Task {
            try await provider.addAccount(
                alias: alias,
                method: method,
                force: force,
                onPendingSignIn: { pending in
                    Task { @MainActor in
                        // The flow may already be over by the time this hop runs; don't leave a stale link.
                        guard self.pendingAddAccount == request else { return }
                        self.pendingSignIn = pending
                    }
                }
            )
        }
        activeOAuthTask = task

        do {
            let added = try await task.value
            pendingAddAccount = nil
            pendingSignIn = nil
            await loadProvider(targetID, fetchQuota: true)
            showBanner(kind: .success, message: "Added \(targetID.displayName) account \"\(added.alias)\".")
        } catch AgentSwitchError.oauthCancelled {
            // Cancelled by the user; nothing to report.
        } catch {
            addAccountError = error.localizedDescription
        }

        activeOAuthTask = nil
        pendingAddAccount = nil
        pendingSignIn = nil
        isPerformingAction = false
    }

    public func cancelPendingAddAccount() {
        activeOAuthTask?.cancel()
        activeOAuthTask = nil
    }

    public func deleteProfile(providerID: ProviderID, alias: String) async {
        let provider = registry.provider(for: providerID)
        isPerformingAction = true
        errorMessage = nil

        do {
            let deleted = try await provider.deleteProfile(alias: alias)
            await loadProvider(providerID, fetchQuota: false)
            if deleted {
                showBanner(kind: .info, message: "Removed profile \"\(alias)\" from \(providerID.displayName).")
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        isPerformingAction = false
    }

    public func renameProfile(providerID: ProviderID, from oldAlias: String, to newAlias: String) async throws {
        let provider = registry.provider(for: providerID)
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }

        let renamed = try await provider.renameProfile(from: oldAlias, to: newAlias)
        await loadProvider(providerID, fetchQuota: true)
        showBanner(kind: .success, message: "Renamed \"\(oldAlias)\" → \"\(renamed.alias)\".")
    }

    public func exportProfile(
        providerID: ProviderID,
        alias: String,
        passphrase: String?
    ) throws -> ExportedCredentialResult {
        try transferService.exportProfile(provider: providerID, alias: alias, passphrase: passphrase)
    }

    public func exportProfileToFile(
        providerID: ProviderID,
        alias: String,
        destinationURL: URL,
        passphrase: String?
    ) throws -> ExportedCredentialResult {
        let result = try transferService.exportProfileToFile(
            provider: providerID,
            alias: alias,
            destinationURL: destinationURL,
            passphrase: passphrase
        )
        let protection = result.isEncrypted ? "encrypted" : "unencrypted"
        showBanner(
            kind: .success,
            message: "Exported \(providerID.displayName) profile \"\(result.alias)\" (\(protection)) to \(destinationURL.lastPathComponent)."
        )
        return result
    }

    public func notifyCopiedExport(providerID: ProviderID, alias: String, encrypted: Bool) {
        let protection = encrypted ? "encrypted" : "unencrypted"
        showBanner(
            kind: .success,
            message: "Copied \(protection) \(providerID.displayName) credential text for \"\(alias)\"."
        )
    }

    public func inspectImportData(_ data: Data) throws -> CredentialBundleHeader {
        try transferService.inspectInput(data)
    }

    public func inspectImportFile(at url: URL) throws -> CredentialBundleHeader {
        try transferService.inspectFile(at: url)
    }

    public func previewImportData(_ data: Data, passphrase: String?) throws -> DecodedCredentialBundle {
        try transferService.previewImport(data, passphrase: passphrase)
    }

    public func importCredentialData(
        _ data: Data,
        passphrase: String?,
        aliasOverride: String?,
        force: Bool,
        suggestedAliasFallback: String? = nil
    ) async throws -> ImportedCredentialResult {
        isPerformingAction = true
        errorMessage = nil
        defer { isPerformingAction = false }

        let result = try transferService.importCredential(
            data,
            passphrase: passphrase,
            aliasOverride: aliasOverride,
            force: force,
            suggestedAliasFallback: suggestedAliasFallback
        )
        if selectedProvider == result.provider {
            await loadProvider(result.provider, fetchQuota: true)
        } else {
            selectedProvider = result.provider
        }
        let emailDetail = result.email.map { " (\($0))" } ?? ""
        showBanner(
            kind: .success,
            message: "Imported \(result.provider.displayName) profile \"\(result.alias)\"\(emailDetail)."
        )
        return result
    }

    public func dismissBanner() {
        banner = nil
    }

    private func showBanner(kind: BannerNotification.Kind, message: String) {
        banner = BannerNotification(kind: kind, message: message)
        let capturedMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if self.banner?.message == capturedMessage {
                self.banner = nil
            }
        }
    }
}
