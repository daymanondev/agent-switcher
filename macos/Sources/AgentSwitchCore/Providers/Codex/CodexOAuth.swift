import Foundation

public struct CodexOAuthConfig: Sendable {
    public static let defaultClientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let defaultCallbackPort: UInt16 = 1455
    public static let defaultCallbackPath = "/auth/callback"

    public let clientId: String
    public let authURL: URL
    public let tokenURL: URL
    public let callbackPort: UInt16

    public init(
        clientId: String? = nil,
        authURL: URL? = nil,
        tokenURL: URL? = nil,
        callbackPort: UInt16 = defaultCallbackPort
    ) {
        let env = ProcessInfo.processInfo.environment
        self.clientId = clientId ?? env["CODEX_OAUTH_CLIENT_ID"] ?? Self.defaultClientID
        self.authURL = authURL ?? URL(string: "https://auth.openai.com/oauth/authorize")!
        self.tokenURL = tokenURL ?? URL(string: env["CODEX_TOKEN_URL"] ?? "https://auth.openai.com/oauth/token")!
        self.callbackPort = callbackPort
    }
}

public final class CodexOAuthService: @unchecked Sendable {
    private let transport: HTTPTransport
    private let browserOpener: BrowserOpening
    private let config: CodexOAuthConfig

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        browserOpener: BrowserOpening = WorkspaceBrowserOpener(),
        config: CodexOAuthConfig = CodexOAuthConfig()
    ) {
        self.transport = transport
        self.browserOpener = browserOpener
        self.config = config
    }

    public func isAccessTokenExpired(_ payload: CodexAuthPayload, bufferSeconds: TimeInterval = 60) -> Bool {
        if payload.isAPIKeyMode {
            return false
        }
        guard let tokens = payload.tokens, !tokens.access_token.isEmpty else {
            return true
        }
        let identity = payload.decodedIdentity
        if let expiresAt = identity.accessTokenExpiresAt {
            return expiresAt.timeIntervalSinceNow <= bufferSeconds
        }
        if let lastRefresh = QuotaMath.parseISO8601Date(payload.last_refresh) {
            return Date().timeIntervalSince(lastRefresh) >= 55 * 60
        }
        return false
    }

    /// Refreshes OpenAI OAuth tokens. Returns updated payload preserving rotated `refresh_token`.
    public func refreshTokens(_ payload: CodexAuthPayload) async throws -> CodexAuthPayload {
        guard let tokens = payload.tokens,
              let refreshToken = tokens.refresh_token,
              !refreshToken.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing refresh_token in Codex auth payload.")
        }

        var request = URLRequest(url: config.tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formURLEncodedBody([
            ("grant_type", "refresh_token"),
            ("client_id", config.clientId),
            ("refresh_token", refreshToken),
        ])

        let response = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let errMessage = parseOAuthError(response)
            throw AgentSwitchError.tokenRefreshError(errMessage, statusCode: response.statusCode)
        }

        let decoded = try JSONDecoder().decode(CodexOAuthTokenResponse.self, from: response.body)
        var updatedTokens = CodexTokens(
            id_token: decoded.id_token ?? tokens.id_token,
            access_token: decoded.access_token,
            refresh_token: decoded.refresh_token ?? refreshToken,
            account_id: tokens.account_id
        )

        var updatedPayload = CodexAuthPayload(
            auth_mode: payload.auth_mode ?? "chatgpt",
            OPENAI_API_KEY: nil,
            tokens: updatedTokens,
            last_refresh: QuotaMath.formatISO8601Date(Date())
        )
        if updatedTokens.account_id == nil {
            updatedTokens.account_id = updatedPayload.decodedIdentity.accountId
            updatedPayload.tokens = updatedTokens
        }
        return updatedPayload
    }

    /// Runs OpenAI PKCE browser OAuth flow on `http://localhost:1455/auth/callback`. The
    /// authorization URL opens in this Mac's browser, or is handed to `onPendingSignIn` so it can
    /// be sent to another device.
    public func authenticateViaBrowser(
        options: BrowserSignInOptions = .local,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> CodexAuthPayload {
        let pkce = PKCEPair.generate()
        let server = try LoopbackOAuthServer(
            port: config.callbackPort,
            callbackPath: CodexOAuthConfig.defaultCallbackPath
        )
        defer { server.close() }

        var authComponents = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        authComponents.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "redirect_uri", value: server.redirectURI),
            URLQueryItem(name: "scope", value: "openid profile email offline_access"),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "originator", value: "codex_cli_rs"),
        ]

        guard let launchURL = authComponents.url else {
            throw AgentSwitchError.oauthFailed("Failed to construct OpenAI OAuth URL.")
        }

        if options.opensLocalBrowser, !browserOpener.open(launchURL) {
            throw AgentSwitchError.oauthFailed("Unable to open default browser for ChatGPT sign-in.")
        }
        server.reportPendingSignIn(authorizationURL: launchURL, options: options, to: onPendingSignIn)

        let callback = try await server.waitForCallback(expectedState: pkce.state, timeoutSeconds: options.timeoutSeconds)

        var tokenRequest = URLRequest(url: config.tokenURL)
        tokenRequest.httpMethod = "POST"
        tokenRequest.timeoutInterval = 15
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenRequest.httpBody = formURLEncodedBody([
            ("grant_type", "authorization_code"),
            ("client_id", config.clientId),
            ("code", callback.code),
            ("redirect_uri", server.redirectURI),
            ("code_verifier", pkce.codeVerifier),
        ])

        let response = try await transport.send(tokenRequest)
        guard (200..<300).contains(response.statusCode) else {
            throw AgentSwitchError.oauthFailed(parseOAuthError(response))
        }

        let decoded = try JSONDecoder().decode(CodexOAuthTokenResponse.self, from: response.body)
        var tokens = CodexTokens(
            id_token: decoded.id_token,
            access_token: decoded.access_token,
            refresh_token: decoded.refresh_token,
            account_id: nil
        )
        var payload = CodexAuthPayload(
            auth_mode: "chatgpt",
            OPENAI_API_KEY: nil,
            tokens: tokens,
            last_refresh: QuotaMath.formatISO8601Date(Date())
        )
        tokens.account_id = payload.decodedIdentity.accountId
        payload.tokens = tokens
        return payload
    }

    public static func buildAPIKeyPayload(_ rawKey: String) throws -> CodexAuthPayload {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentSwitchError.invalidAPIKey
        }
        return CodexAuthPayload(
            auth_mode: "apikey",
            OPENAI_API_KEY: trimmed,
            tokens: nil,
            last_refresh: nil
        )
    }

    private func parseOAuthError(_ response: HTTPResponse) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] {
            if let errorObj = json["error"] as? [String: Any], let msg = errorObj["message"] as? String {
                return msg
            }
            if let desc = json["error_description"] as? String {
                return desc
            }
            if let err = json["error"] as? String {
                return err
            }
        }
        let text = String(data: response.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return text?.isEmpty == false ? text! : "HTTP \(response.statusCode)"
    }
}
