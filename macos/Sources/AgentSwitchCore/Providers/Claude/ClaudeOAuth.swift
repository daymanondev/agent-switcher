import Foundation

public struct ClaudeOAuthConfig: Sendable {
    public static let defaultClientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    public static let defaultCallbackPath = "/callback"
    public static let defaultScopes = "user:profile user:inference user:sessions:claude_code"

    public let clientId: String
    public let authURL: URL
    public let tokenURL: URL
    public let callbackPort: UInt16

    public init(
        clientId: String? = nil,
        authURL: URL? = nil,
        tokenURL: URL? = nil,
        callbackPort: UInt16 = 0
    ) {
        let env = ProcessInfo.processInfo.environment
        self.clientId = clientId ?? env["CLAUDE_OAUTH_CLIENT_ID"] ?? Self.defaultClientID
        self.authURL = authURL
            ?? env["CLAUDE_AUTH_URL"].flatMap(URL.init(string:))
            ?? URL(string: "https://claude.ai/oauth/authorize")!
        self.tokenURL = tokenURL
            ?? env["CLAUDE_TOKEN_URL"].flatMap(URL.init(string:))
            ?? URL(string: "https://console.anthropic.com/v1/oauth/token")!
        self.callbackPort = callbackPort
    }
}

public final class ClaudeOAuthService: @unchecked Sendable {
    private let transport: HTTPTransport
    private let browserOpener: BrowserOpening
    private let config: ClaudeOAuthConfig

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        browserOpener: BrowserOpening = WorkspaceBrowserOpener(),
        config: ClaudeOAuthConfig = ClaudeOAuthConfig()
    ) {
        self.transport = transport
        self.browserOpener = browserOpener
        self.config = config
    }

    public func isAccessTokenExpired(
        _ payload: ClaudeProfilePayload,
        bufferSeconds: TimeInterval = 60
    ) -> Bool {
        payload.claudeAiOauth.isExpired(bufferSeconds: bufferSeconds)
    }

    /// Refreshes Anthropic OAuth tokens and preserves profile metadata / rotated refresh tokens.
    public func refreshTokens(_ payload: ClaudeProfilePayload) async throws -> ClaudeProfilePayload {
        guard let refreshToken = payload.claudeAiOauth.refreshToken, !refreshToken.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing refreshToken in Claude Code profile.")
        }

        let bodyDict: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": config.clientId,
        ]
        var request = URLRequest(url: config.tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyDict)

        let response = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            throw AgentSwitchError.tokenRefreshError(
                parseOAuthError(response),
                statusCode: response.statusCode
            )
        }

        let decoded = try JSONDecoder().decode(ClaudeOAuthTokenResponse.self, from: response.body)
        let expiresAtMs: Int64? = decoded.expires_in.map {
            Int64((Date().timeIntervalSince1970 + TimeInterval($0)) * 1000.0)
        } ?? payload.claudeAiOauth.expiresAt

        let updatedOAuth = ClaudeOAuthData(
            accessToken: decoded.access_token,
            refreshToken: decoded.refresh_token ?? refreshToken,
            expiresAt: expiresAtMs,
            refreshTokenExpiresAt: payload.claudeAiOauth.refreshTokenExpiresAt,
            scopes: decoded.scope.map { $0.split(separator: " ").map(String.init) }
                ?? payload.claudeAiOauth.scopes,
            subscriptionType: payload.claudeAiOauth.subscriptionType,
            rateLimitTier: payload.claudeAiOauth.rateLimitTier
        )

        return ClaudeProfilePayload(
            claudeAiOauth: updatedOAuth,
            email: decoded.account?.email_address ?? payload.email,
            displayName: payload.displayName,
            organizationUuid: decoded.organization?.uuid ?? payload.organizationUuid,
            accountUuid: decoded.account?.uuid ?? payload.accountUuid
        )
    }

    /// Runs Anthropic PKCE browser OAuth flow with a loopback callback. The authorization URL opens
    /// in this Mac's browser, or is handed to `onPendingSignIn` so it can be sent to another device.
    public func authenticateViaBrowser(
        options: BrowserSignInOptions = .local,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> ClaudeProfilePayload {
        let pkce = PKCEPair.generate()
        let server = try LoopbackOAuthServer(
            port: config.callbackPort,
            callbackPath: ClaudeOAuthConfig.defaultCallbackPath
        )
        defer { server.close() }

        var authComponents = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        authComponents.queryItems = [
            URLQueryItem(name: "code", value: "true"),
            URLQueryItem(name: "client_id", value: config.clientId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: server.redirectURI),
            URLQueryItem(name: "scope", value: ClaudeOAuthConfig.defaultScopes),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: pkce.state),
        ]

        guard let launchURL = authComponents.url else {
            throw AgentSwitchError.oauthFailed("Failed to construct Claude OAuth URL.")
        }
        if options.opensLocalBrowser, !browserOpener.open(launchURL) {
            throw AgentSwitchError.oauthFailed("Unable to open default browser for Claude sign-in.")
        }
        server.reportPendingSignIn(authorizationURL: launchURL, options: options, to: onPendingSignIn)

        let callback = try await server.waitForCallback(expectedState: pkce.state, timeoutSeconds: options.timeoutSeconds)

        let tokenBody: [String: String] = [
            "grant_type": "authorization_code",
            "code": callback.code,
            "state": pkce.state,
            "client_id": config.clientId,
            "redirect_uri": server.redirectURI,
            "code_verifier": pkce.codeVerifier,
        ]
        var tokenRequest = URLRequest(url: config.tokenURL)
        tokenRequest.httpMethod = "POST"
        tokenRequest.timeoutInterval = 15
        tokenRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        tokenRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        tokenRequest.httpBody = try JSONSerialization.data(withJSONObject: tokenBody)

        let response = try await transport.send(tokenRequest)
        guard (200..<300).contains(response.statusCode) else {
            throw AgentSwitchError.oauthFailed(parseOAuthError(response))
        }

        let decoded = try JSONDecoder().decode(ClaudeOAuthTokenResponse.self, from: response.body)
        let expiresAtMs: Int64? = decoded.expires_in.map {
            Int64((Date().timeIntervalSince1970 + TimeInterval($0)) * 1000.0)
        }
        let scopes = decoded.scope?.split(separator: " ").map(String.init)
            ?? ClaudeOAuthConfig.defaultScopes.split(separator: " ").map(String.init)

        return ClaudeProfilePayload(
            claudeAiOauth: ClaudeOAuthData(
                accessToken: decoded.access_token,
                refreshToken: decoded.refresh_token,
                expiresAt: expiresAtMs,
                scopes: scopes
            ),
            email: decoded.account?.email_address,
            displayName: nil,
            organizationUuid: decoded.organization?.uuid,
            accountUuid: decoded.account?.uuid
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
        return "Claude OAuth error (HTTP \(response.statusCode))"
    }
}
