import Foundation

public struct GeminiCLIOAuthConfig: Sendable {
    public let clientId: String?
    public let clientSecret: String?
    public let tokenURL: URL
    public let authURL: URL
    public let userInfoURL: URL
    public let geminiBinaryPath: String?
    public let oauth2ScriptURL: URL?
    public let oauthConfigURL: URL

    public init(
        clientId: String? = nil,
        clientSecret: String? = nil,
        tokenURL: URL? = nil,
        authURL: URL? = nil,
        userInfoURL: URL? = nil,
        geminiBinaryPath: String? = nil,
        oauth2ScriptURL: URL? = nil,
        oauthConfigURL: URL? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        self.clientId = clientId ?? env["GEMINI_CLI_OAUTH_CLIENT_ID"]
        self.clientSecret = clientSecret ?? env["GEMINI_CLI_OAUTH_CLIENT_SECRET"]
        self.tokenURL = tokenURL
            ?? URL(string: env["GEMINI_CLI_TOKEN_URL"] ?? "https://oauth2.googleapis.com/token")!
        self.authURL = authURL
            ?? URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        self.userInfoURL = userInfoURL
            ?? URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
        self.geminiBinaryPath = geminiBinaryPath ?? env["GEMINI_BIN"]
        self.oauth2ScriptURL = oauth2ScriptURL
        self.oauthConfigURL = oauthConfigURL ?? Self.defaultOAuthConfigURL()
    }

    public static func defaultOAuthConfigURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        let root: URL
        if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
            root = URL(fileURLWithPath: xdg)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        }
        return root.appendingPathComponent("agy-switcher").appendingPathComponent("gemini-oauth.json")
    }
}

public final class GeminiCLIOAuthService: @unchecked Sendable {
    public static let defaultScopes = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
    ].joined(separator: " ")

    private let transport: HTTPTransport
    private let browserOpener: BrowserOpening
    private let config: GeminiCLIOAuthConfig
    private let lock = NSLock()
    private var cachedCredentials: OAuthClientCredentials?

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        browserOpener: BrowserOpening = WorkspaceBrowserOpener(),
        config: GeminiCLIOAuthConfig = GeminiCLIOAuthConfig()
    ) {
        self.transport = transport
        self.browserOpener = browserOpener
        self.config = config
    }

    public func isAccessTokenExpired(
        _ payload: GeminiCLIProfilePayload,
        bufferSeconds: TimeInterval = 60
    ) -> Bool {
        payload.creds.isExpired(bufferSeconds: bufferSeconds)
    }

    public func resolveOAuthClientCandidates() -> (candidates: [OAuthClientCredentials], fromAutoDiscovery: Bool) {
        if let clientId = config.clientId, !clientId.isEmpty,
           let clientSecret = config.clientSecret, !clientSecret.isEmpty {
            return ([OAuthClientCredentials(clientId: clientId, clientSecret: clientSecret)], false)
        }

        if let cached = lock.withLock({ cachedCredentials }) {
            return ([cached], false)
        }

        if let stored = readCachedOAuthConfig(from: config.oauthConfigURL) {
            lock.withLock { cachedCredentials = stored }
            return ([stored], false)
        }

        if let scriptURL = Self.findOAuth2ScriptURL(
            explicitScriptURL: config.oauth2ScriptURL,
            explicitBinaryPath: config.geminiBinaryPath
        ) {
            let extracted = AntigravityOAuthService.extractOAuthCandidates(fromBinaryAt: scriptURL.path)
            if !extracted.isEmpty {
                return (extracted, true)
            }
        }

        return ([], false)
    }

    public func refreshTokens(_ payload: GeminiCLIProfilePayload) async throws -> GeminiCLIProfilePayload {
        guard let refreshToken = payload.refresh_token, !refreshToken.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing refresh_token in Gemini CLI profile.")
        }

        let (candidates, fromAutoDiscovery) = resolveOAuthClientCandidates()
        guard !candidates.isEmpty else {
            throw AgentSwitchError.oauthCredentialsMissing(
                "Gemini CLI OAuth client credentials not found. Install `gemini` CLI or configure ~/.config/agy-switcher/gemini-oauth.json."
            )
        }

        var lastError: AgentSwitchError?
        for creds in candidates {
            var request = URLRequest(url: config.tokenURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = formURLEncodedBody([
                ("client_id", creds.clientId),
                ("client_secret", creds.clientSecret),
                ("grant_type", "refresh_token"),
                ("refresh_token", refreshToken),
            ])

            let response = try await transport.send(request)
            if !(200..<300).contains(response.statusCode) {
                let (errCode, errMessage) = parseOAuthError(response)
                let error = AgentSwitchError.tokenRefreshError(errMessage, statusCode: response.statusCode)
                lastError = error
                if fromAutoDiscovery && (errCode == "invalid_client" || errCode == "unauthorized_client") {
                    continue
                }
                throw error
            }

            let decoded = try JSONDecoder().decode(GoogleTokenRefreshResponse.self, from: response.body)
            cacheWorkingCredentials(creds, writeToDisk: fromAutoDiscovery)

            let expiryMs = Int64((Date().timeIntervalSince1970 + TimeInterval(decoded.expires_in)) * 1000.0)
            return GeminiCLIProfilePayload(
                access_token: decoded.access_token,
                refresh_token: decoded.refresh_token ?? refreshToken,
                scope: payload.scope,
                token_type: decoded.token_type ?? payload.token_type ?? "Bearer",
                id_token: payload.id_token,
                expiry_date: expiryMs,
                email: payload.resolvedEmail
            )
        }

        throw lastError ?? AgentSwitchError.tokenRefreshError("Failed to refresh Gemini CLI OAuth token.")
    }

    /// Runs Google PKCE OAuth flow for Gemini CLI. The authorization URL opens in this Mac's
    /// browser, or is handed to `onPendingSignIn` so it can be sent to another device.
    public func authenticateViaBrowser(
        options: BrowserSignInOptions = .local,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> GeminiCLIProfilePayload {
        let (candidates, fromAutoDiscovery) = resolveOAuthClientCandidates()
        guard let creds = candidates.first else {
            throw AgentSwitchError.oauthCredentialsMissing(
                "Gemini CLI OAuth client credentials not found. Install `gemini` CLI or configure ~/.config/agy-switcher/gemini-oauth.json."
            )
        }

        let pkce = PKCEPair.generate()
        let server = try LoopbackOAuthServer(callbackPath: "/oauth2callback")
        defer { server.close() }

        var authComponents = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        authComponents.queryItems = [
            URLQueryItem(name: "client_id", value: creds.clientId),
            URLQueryItem(name: "redirect_uri", value: server.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.defaultScopes),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]

        guard let launchURL = authComponents.url else {
            throw AgentSwitchError.oauthFailed("Failed to construct Gemini CLI OAuth URL.")
        }
        if options.opensLocalBrowser, !browserOpener.open(launchURL) {
            throw AgentSwitchError.oauthFailed("Unable to open default browser for Google sign-in.")
        }
        server.reportPendingSignIn(authorizationURL: launchURL, options: options, to: onPendingSignIn)

        let callback = try await server.waitForCallback(expectedState: pkce.state, timeoutSeconds: options.timeoutSeconds)

        var tokenRequest = URLRequest(url: config.tokenURL)
        tokenRequest.httpMethod = "POST"
        tokenRequest.timeoutInterval = 15
        tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        tokenRequest.httpBody = formURLEncodedBody([
            ("code", callback.code),
            ("client_id", creds.clientId),
            ("client_secret", creds.clientSecret),
            ("redirect_uri", server.redirectURI),
            ("grant_type", "authorization_code"),
            ("code_verifier", pkce.codeVerifier),
        ])

        let tokenResponse = try await transport.send(tokenRequest)
        guard (200..<300).contains(tokenResponse.statusCode) else {
            let (_, msg) = parseOAuthError(tokenResponse)
            throw AgentSwitchError.oauthFailed(msg)
        }

        struct ExchangeResponse: Codable {
            let access_token: String
            let refresh_token: String?
            let token_type: String?
            let expires_in: Int
            let scope: String?
            let id_token: String?
        }

        let decoded = try JSONDecoder().decode(ExchangeResponse.self, from: tokenResponse.body)
        cacheWorkingCredentials(creds, writeToDisk: fromAutoDiscovery)

        let email = await fetchUserEmail(accessToken: decoded.access_token)
            ?? decoded.id_token.flatMap { JWTDecoder.decodePayload($0)?["email"] as? String }

        let expiryMs = Int64((Date().timeIntervalSince1970 + TimeInterval(decoded.expires_in)) * 1000.0)
        return GeminiCLIProfilePayload(
            access_token: decoded.access_token,
            refresh_token: decoded.refresh_token,
            scope: decoded.scope ?? Self.defaultScopes,
            token_type: decoded.token_type ?? "Bearer",
            id_token: decoded.id_token,
            expiry_date: expiryMs,
            email: email
        )
    }

    public static func findOAuth2ScriptURL(
        explicitScriptURL: URL? = nil,
        explicitBinaryPath: String? = nil
    ) -> URL? {
        if let explicitScriptURL, FileManager.default.fileExists(atPath: explicitScriptURL.path) {
            return explicitScriptURL
        }

        let relativeScript = "node_modules/@google/gemini-cli-core/dist/src/code_assist/oauth2.js"
        var candidates: [String] = [
            "/opt/homebrew/lib/node_modules/@google/gemini-cli/\(relativeScript)",
            "/usr/local/lib/node_modules/@google/gemini-cli/\(relativeScript)",
        ]

        let binCandidates = [
            explicitBinaryPath,
            "/opt/homebrew/bin/gemini",
            "/usr/local/bin/gemini",
        ].compactMap { $0 }

        for binPath in binCandidates where FileManager.default.fileExists(atPath: binPath) {
            let resolved = URL(fileURLWithPath: binPath).resolvingSymlinksInPath()
            // Typical npm global binary is .../libexec/lib/node_modules/@google/gemini-cli/bundle/gemini.js
            // or .../@google/gemini-cli/dist/index.js
            var dir = resolved.deletingLastPathComponent()
            for _ in 0..<5 {
                let candidate = dir.appendingPathComponent(relativeScript).path
                candidates.insert(candidate, at: 0)
                dir = dir.deletingLastPathComponent()
            }
        }

        for path in candidates where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private func fetchUserEmail(accessToken: String) async -> String? {
        var req = URLRequest(url: config.userInfoURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        guard let response = try? await transport.send(req),
              (200..<300).contains(response.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any],
              let email = json["email"] as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }

    private func readCachedOAuthConfig(from url: URL) -> OAuthClientCredentials? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(OAuthClientCredentials.self, from: data),
              !decoded.clientId.isEmpty,
              !decoded.clientSecret.isEmpty else {
            return nil
        }
        return decoded
    }

    private func cacheWorkingCredentials(_ creds: OAuthClientCredentials, writeToDisk: Bool) {
        lock.withLock { cachedCredentials = creds }
        guard writeToDisk else { return }
        if let encoded = try? JSONEncoder().encode(creds) {
            try? AtomicFileWriter.writeAtomic(encoded, to: config.oauthConfigURL)
        }
    }

    private func parseOAuthError(_ response: HTTPResponse) -> (String?, String) {
        if let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] {
            let code = json["error"] as? String
            let desc = json["error_description"] as? String
            if let desc, !desc.isEmpty {
                return (code, code.map { "\($0): \(desc)" } ?? desc)
            }
            if let code { return (code, code) }
        }
        return (nil, "Gemini CLI OAuth error (HTTP \(response.statusCode))")
    }
}
