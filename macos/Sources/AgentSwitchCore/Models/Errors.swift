import Foundation

public enum AgentSwitchError: LocalizedError, Equatable {
    case invalidAlias(String)
    case profileAlreadyExists(String)
    case profileNotFound(String)
    case noActiveSession(ProviderID)
    case noProfilesAvailable(ProviderID)
    case unsupportedMethod(String)
    case invalidAPIKey
    case keychainError(message: String, exitCode: Int32? = nil)
    case tokenParseError(String)
    case tokenRefreshError(String, statusCode: Int? = nil)
    case oauthCredentialsMissing(String)
    case oauthCancelled
    case oauthFailed(String)
    case apiError(message: String, statusCode: Int? = nil)
    case networkError(String)
    case fileIOError(String)
    case invalidCredentialBundle(String)
    case passphraseRequired
    case invalidPassphrase

    public var errorDescription: String? {
        switch self {
        case .invalidAlias(let msg):
            return msg
        case .profileAlreadyExists(let alias):
            return "Profile \"\(alias)\" already exists. Enable overwrite to replace it."
        case .profileNotFound(let alias):
            return "Profile \"\(alias)\" was not found."
        case .noActiveSession(let provider):
            return "No active \(provider.displayName) session found on this Mac. Sign in first or use Add Account."
        case .noProfilesAvailable(let provider):
            return "No saved \(provider.displayName) profiles available to evaluate."
        case .unsupportedMethod(let msg):
            return msg
        case .invalidAPIKey:
            return "Please enter a valid non-empty OpenAI API key."
        case .keychainError(let message, _):
            return "Keychain error: \(message)"
        case .tokenParseError(let msg):
            return "Failed to parse credential payload: \(msg)"
        case .tokenRefreshError(let msg, _):
            return "Token refresh failed: \(msg)"
        case .oauthCredentialsMissing(let msg):
            return msg
        case .oauthCancelled:
            return "Browser sign-in was cancelled."
        case .oauthFailed(let msg):
            return "Sign-in failed: \(msg)"
        case .apiError(let message, _):
            return message
        case .networkError(let msg):
            return "Network error: \(msg)"
        case .fileIOError(let msg):
            return "File error: \(msg)"
        case .invalidCredentialBundle(let msg):
            return "Invalid credential bundle: \(msg)"
        case .passphraseRequired:
            return "This credential bundle is encrypted. Enter its passphrase to import."
        case .invalidPassphrase:
            return "Incorrect passphrase or corrupted credential bundle."
        }
    }
}
