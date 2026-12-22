import Foundation

/// Supported AI agent providers in Agent Switch.
public enum ProviderID: String, CaseIterable, Codable, Sendable, Identifiable {
    case antigravity
    case codex
    case claude
    case gemini

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        case .claude: return "Claude"
        case .gemini: return "Gemini CLI"
        }
    }

    public var cliName: String {
        switch self {
        case .antigravity: return "agy"
        case .codex: return "codex"
        case .claude: return "claude"
        case .gemini: return "gemini"
        }
    }

    public var iconSystemName: String {
        switch self {
        case .antigravity: return "sparkles"
        case .codex: return "terminal"
        case .claude: return "brain.head.profile"
        case .gemini: return "diamond"
        }
    }

    public var keychainServiceName: String {
        switch self {
        case .antigravity: return "gemini"
        case .codex: return "codex-switcher"
        case .claude: return "claude-switcher"
        case .gemini: return "gemini-cli-switcher"
        }
    }
}

/// A single rate-limit / quota window (e.g. 5-hour rolling, Weekly, Gemini Overall).
public struct QuotaWindow: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let remainingFraction: Double
    public let percentage: Int
    public let resetTime: Date?
    public let humanCountdown: String
    public let disabled: Bool

    public init(
        id: String,
        label: String,
        remainingFraction: Double,
        percentage: Int,
        resetTime: Date? = nil,
        humanCountdown: String,
        disabled: Bool = false
    ) {
        self.id = id
        self.label = label
        self.remainingFraction = remainingFraction
        self.percentage = percentage
        self.resetTime = resetTime
        self.humanCountdown = humanCountdown
        self.disabled = disabled
    }
}

/// Normalized quota & usability summary for a provider account.
public struct AccountQuota: Codable, Sendable, Equatable {
    public let tierId: String
    public let tierDisplayName: String
    public let isPaidTier: Bool
    public let isUsable: Bool
    public let isApiKey: Bool
    public let primaryWindow: QuotaWindow?
    public let secondaryWindow: QuotaWindow?
    public let extraWindows: [QuotaWindow]
    public let overallScore: Double
    public let fetchedAt: Date
    public let notes: [String]
    public let errorMessage: String?

    public init(
        tierId: String,
        tierDisplayName: String,
        isPaidTier: Bool,
        isUsable: Bool,
        isApiKey: Bool = false,
        primaryWindow: QuotaWindow? = nil,
        secondaryWindow: QuotaWindow? = nil,
        extraWindows: [QuotaWindow] = [],
        overallScore: Double,
        fetchedAt: Date = Date(),
        notes: [String] = [],
        errorMessage: String? = nil
    ) {
        self.tierId = tierId
        self.tierDisplayName = tierDisplayName
        self.isPaidTier = isPaidTier
        self.isUsable = isUsable
        self.isApiKey = isApiKey
        self.primaryWindow = primaryWindow
        self.secondaryWindow = secondaryWindow
        self.extraWindows = extraWindows
        self.overallScore = overallScore
        self.fetchedAt = fetchedAt
        self.notes = notes
        self.errorMessage = errorMessage
    }
}

/// Summary of a stored account profile, optionally enriched with live quota data.
public struct AccountProfileSummary: Identifiable, Sendable, Equatable {
    public var id: String { "\(provider.rawValue):\(alias)" }
    public let provider: ProviderID
    public let alias: String
    public let email: String?
    public let planLabel: String?
    public let authMode: String?
    public let isActive: Bool
    public let isExpired: Bool
    public let quota: AccountQuota?

    public init(
        provider: ProviderID,
        alias: String,
        email: String? = nil,
        planLabel: String? = nil,
        authMode: String? = nil,
        isActive: Bool,
        isExpired: Bool = false,
        quota: AccountQuota? = nil
    ) {
        self.provider = provider
        self.alias = alias
        self.email = email
        self.planLabel = planLabel
        self.authMode = authMode
        self.isActive = isActive
        self.isExpired = isExpired
        self.quota = quota
    }
}

/// Metadata describing the currently active credential on disk / Keychain for a provider.
public struct ActiveSessionInfo: Sendable, Equatable {
    public let provider: ProviderID
    public let email: String?
    public let matchedAlias: String?
    public let authMode: String?

    public init(
        provider: ProviderID,
        email: String? = nil,
        matchedAlias: String? = nil,
        authMode: String? = nil
    ) {
        self.provider = provider
        self.email = email
        self.matchedAlias = matchedAlias
        self.authMode = authMode
    }
}

/// Result returned after switching active account profile.
public struct SwitchResult: Sendable, Equatable {
    public let provider: ProviderID
    public let alias: String
    public let previousAlias: String?
    public let email: String?

    public init(
        provider: ProviderID,
        alias: String,
        previousAlias: String? = nil,
        email: String? = nil
    ) {
        self.provider = provider
        self.alias = alias
        self.previousAlias = previousAlias
        self.email = email
    }
}

/// Supported methods for adding a new account profile directly in the app.
public enum AddAccountMethod: Sendable, Equatable {
    case browserOAuth(BrowserSignInOptions)
    case apiKey(String)
}

/// Extensible provider adapter contract (Antigravity, Codex, and future CLI agents).
public protocol AccountProvider: Sendable {
    var id: ProviderID { get }
    var displayName: String { get }
    var iconSystemName: String { get }
    var supportsAPIKey: Bool { get }

    func getActiveSession() async throws -> ActiveSessionInfo?
    func listProfiles() async throws -> [AccountProfileSummary]
    func listProfilesWithQuota() async throws -> [AccountProfileSummary]
    func saveActiveProfile(alias: String, force: Bool) async throws -> AccountProfileSummary
    /// `onPendingSignIn` receives the in-progress browser sign-in, so the UI can relay the login
    /// link to another device and paste the callback URL back.
    func addAccount(
        alias: String,
        method: AddAccountMethod,
        force: Bool,
        onPendingSignIn: PendingSignInReporter?
    ) async throws -> AccountProfileSummary
    func switchProfile(alias: String) async throws -> SwitchResult
    func switchToBest() async throws -> SwitchResult
    func deleteProfile(alias: String) async throws -> Bool
    func renameProfile(from oldAlias: String, to newAlias: String) async throws -> AccountProfileSummary
}
