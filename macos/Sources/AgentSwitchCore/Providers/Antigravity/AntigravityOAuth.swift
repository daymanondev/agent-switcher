import Foundation
import AppKit

public protocol BrowserOpening: Sendable {
    @discardableResult
    func open(_ url: URL) -> Bool
}

public struct WorkspaceBrowserOpener: BrowserOpening {
    public init() {}

    @discardableResult
    public func open(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }
}

public struct OAuthClientCredentials: Codable, Sendable, Equatable {
    public let clientId: String
    public let clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId
        self.clientSecret = clientSecret
    }
}

public struct AntigravityOAuthConfig: Sendable {
    public let clientId: String?
    public let clientSecret: String?
    public let tokenURL: URL
    public let authURL: URL
    public let userInfoURL: URL
    public let agyBinaryPath: String?
    public let oauthConfigURL: URL

    public init(
        clientId: String? = nil,
        clientSecret: String? = nil,
        tokenURL: URL? = nil,
        authURL: URL? = nil,
        userInfoURL: URL? = nil,
        agyBinaryPath: String? = nil,
        oauthConfigURL: URL? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        self.clientId = clientId ?? env["AGY_OAUTH_CLIENT_ID"]
        self.clientSecret = clientSecret ?? env["AGY_OAUTH_CLIENT_SECRET"]
        self.tokenURL = tokenURL
            ?? URL(string: env["AGY_TOKEN_URL"] ?? "https://oauth2.googleapis.com/token")!
        self.authURL = authURL
            ?? URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        self.userInfoURL = userInfoURL
            ?? URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
        self.agyBinaryPath = agyBinaryPath ?? env["AGY_BIN"]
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
        return root.appendingPathComponent("agy-switcher").appendingPathComponent("oauth.json")
    }
}

public final class AntigravityOAuthService: @unchecked Sendable {
    public static let googleScopes = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
        "https://www.googleapis.com/auth/aicode",
    ].joined(separator: " ")

    private let transport: HTTPTransport
    private let browserOpener: BrowserOpening
    private let config: AntigravityOAuthConfig
    private let lock = NSLock()
    private var cachedCredentials: OAuthClientCredentials?

    public init(
        transport: HTTPTransport = URLSessionHTTPTransport(),
        browserOpener: BrowserOpening = WorkspaceBrowserOpener(),
        config: AntigravityOAuthConfig = AntigravityOAuthConfig()
    ) {
        self.transport = transport
        self.browserOpener = browserOpener
        self.config = config
    }

    public static func findAgyBinaryPath(explicitPath: String? = nil) -> String? {
        let fm = FileManager.default
        if let explicitPath, !explicitPath.isEmpty, fm.isReadableFile(atPath: explicitPath) {
            return explicitPath
        }
        let env = ProcessInfo.processInfo.environment
        if let envBin = env["AGY_BIN"], !envBin.isEmpty, fm.isReadableFile(atPath: envBin) {
            return envBin
        }

        var candidates: [String] = []
        if let pathEnv = env["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("agy").path)
            }
        }
        let home = fm.homeDirectoryForCurrentUser.path
        candidates.append(contentsOf: [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ])

        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    public static func extractOAuthCandidates(fromBinaryAt path: String) -> [OAuthClientCredentials] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let content = String(data: data, encoding: .isoLatin1) else {
            return []
        }

        let idMatches = uniqueMatches(
            pattern: #"\d{10,15}-[a-z0-9]{20,40}\.apps\.googleusercontent\.com"#,
            in: content
        )
        let secretMatches = uniqueMatches(
            pattern: #"GOCSPX-[A-Za-z0-9_-]{28}"#,
            in: content
        )

        guard !idMatches.isEmpty, !secretMatches.isEmpty else {
            return []
        }

        var pairs: [OAuthClientCredentials] = []
        var seen = Set<String>()
        func addPair(_ clientId: String, _ clientSecret: String) {
            let key = "\(clientId):\(clientSecret)"
            if seen.insert(key).inserted {
                pairs.append(OAuthClientCredentials(clientId: clientId, clientSecret: clientSecret))
            }
        }

        if let primaryIdx = idMatches.firstIndex(where: { $0.hasPrefix("1071006060591-") }),
           primaryIdx < secretMatches.count {
            addPair(idMatches[primaryIdx], secretMatches[primaryIdx])
        }

        for i in 0..<min(idMatches.count, secretMatches.count) {
            addPair(idMatches[i], secretMatches[i])
        }
        for id in idMatches {
            for secret in secretMatches {
                addPair(id, secret)
            }
        }
        return pairs
    }

    public func resolveOAuthClientCandidates() -> (candidates: [OAuthClientCredentials], fromAutoDiscovery: Bool) {
        if let clientId = config.clientId, !clientId.isEmpty,
           let clientSecret = config.clientSecret, !clientSecret.isEmpty {
            return ([OAuthClientCredentials(clientId: clientId, clientSecret: clientSecret)], false)
        }

        if let cached = readCachedCredentials() {
            return ([cached], false)
        }

        if let stored = readCachedOAuthConfig(from: config.oauthConfigURL) {
            writeCachedCredentials(stored)
            return ([stored], false)
        }

        if let agyPath = Self.findAgyBinaryPath(explicitPath: config.agyBinaryPath) {
            let extracted = Self.extractOAuthCandidates(fromBinaryAt: agyPath)
            if !extracted.isEmpty {
                return (extracted, true)
            }
        }

        return ([], false)
    }

    public func isTokenExpired(_ token: OAuthToken, bufferSeconds: TimeInterval = 300) -> Bool {
        guard let expiryDate = QuotaMath.parseISO8601Date(token.expiry) else {
            return true
        }
        return expiryDate.timeIntervalSinceNow <= bufferSeconds
    }

    public func refreshOAuthToken(_ token: OAuthToken) async throws -> OAuthToken {
        guard !token.refresh_token.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing refresh_token in Antigravity token payload.")
        }

        let (candidates, fromAutoDiscovery) = resolveOAuthClientCandidates()
        guard !candidates.isEmpty else {
            throw AgentSwitchError.oauthCredentialsMissing(
                "OAuth client credentials not found. Install `agy` CLI, or configure ~/.config/agy-switcher/oauth.json."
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
                ("refresh_token", token.refresh_token),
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

            let expiryDate = Date().addingTimeInterval(TimeInterval(decoded.expires_in))
            return OAuthToken(
                access_token: decoded.access_token,
                token_type: decoded.token_type ?? token.token_type,
                refresh_token: decoded.refresh_token ?? token.refresh_token,
                expiry: QuotaMath.formatISO8601Date(expiryDate),
                expires_in: decoded.expires_in
            )
        }

        throw lastError ?? AgentSwitchError.tokenRefreshError("Failed to refresh Antigravity OAuth token.")
    }

    public func ensureFreshPayload(_ payload: AntigravityPayload, bufferSeconds: TimeInterval = 60) async throws -> AntigravityPayload {
        if !isTokenExpired(payload.token, bufferSeconds: bufferSeconds) {
            return payload
        }
        let refreshed = try await refreshOAuthToken(payload.token)
        return AntigravityPayload(
            token: refreshed,
            auth_method: payload.auth_method,
            id_token_email: payload.id_token_email
        )
    }

    /// Runs a PKCE OAuth flow to add a new Google/Antigravity account. The authorization URL opens
    /// in this Mac's browser, or is handed to `onPendingSignIn` so it can be sent to another device.
    public func authenticateViaBrowser(
        options: BrowserSignInOptions = .local,
        onPendingSignIn: PendingSignInReporter? = nil
    ) async throws -> AntigravityPayload {
        let (candidates, fromAutoDiscovery) = resolveOAuthClientCandidates()
        guard let primaryCreds = candidates.first else {
            throw AgentSwitchError.oauthCredentialsMissing(
                "Antigravity OAuth client credentials were not found. Ensure `agy` CLI is installed or sign in via `agy` first and use Save Active."
            )
        }

        let pkce = PKCEPair.generate()
        let server = try LoopbackOAuthServer(port: 0, callbackPath: "/oauth2callback")
        defer { server.close() }

        var authComponents = URLComponents(url: config.authURL, resolvingAgainstBaseURL: false)!
        authComponents.queryItems = [
            URLQueryItem(name: "client_id", value: primaryCreds.clientId),
            URLQueryItem(name: "redirect_uri", value: server.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Self.googleScopes),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
            URLQueryItem(name: "state", value: pkce.state),
            URLQueryItem(name: "code_challenge", value: pkce.codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ]

        guard let launchURL = authComponents.url else {
            throw AgentSwitchError.oauthFailed("Failed to construct Google OAuth URL.")
        }

        if options.opensLocalBrowser, !browserOpener.open(launchURL) {
            throw AgentSwitchError.oauthFailed("Unable to open default browser for Google sign-in.")
        }
        server.reportPendingSignIn(authorizationURL: launchURL, options: options, to: onPendingSignIn)

        let callback = try await server.waitForCallback(expectedState: pkce.state, timeoutSeconds: options.timeoutSeconds)

        var lastError: AgentSwitchError?
        for creds in candidates {
            var tokenRequest = URLRequest(url: config.tokenURL)
            tokenRequest.httpMethod = "POST"
            tokenRequest.timeoutInterval = 15
            tokenRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            tokenRequest.httpBody = formURLEncodedBody([
                ("client_id", creds.clientId),
                ("client_secret", creds.clientSecret),
                ("code", callback.code),
                ("code_verifier", pkce.codeVerifier),
                ("grant_type", "authorization_code"),
                ("redirect_uri", server.redirectURI),
            ])

            let response = try await transport.send(tokenRequest)
            if !(200..<300).contains(response.statusCode) {
                let (errCode, errMsg) = parseOAuthError(response)
                let err = AgentSwitchError.oauthFailed(errMsg)
                lastError = err
                if fromAutoDiscovery && (errCode == "invalid_client" || errCode == "unauthorized_client") {
                    continue
                }
                throw err
            }

            let decoded = try JSONDecoder().decode(GoogleTokenRefreshResponse.self, from: response.body)
            guard let refreshToken = decoded.refresh_token, !refreshToken.isEmpty else {
                throw AgentSwitchError.oauthFailed("Google did not return a refresh_token. Please try signing in again.")
            }

            cacheWorkingCredentials(creds, writeToDisk: fromAutoDiscovery)

            var email: String?
            if let idToken = decoded.id_token,
               let claims = JWTDecoder.decodePayload(idToken),
               let jwtEmail = claims["email"] as? String {
                email = jwtEmail
            }
            if email == nil {
                email = await fetchGoogleUserEmail(accessToken: decoded.access_token)
            }

            let expiryDate = Date().addingTimeInterval(TimeInterval(decoded.expires_in))
            let oauthToken = OAuthToken(
                access_token: decoded.access_token,
                token_type: decoded.token_type ?? "Bearer",
                refresh_token: refreshToken,
                expiry: QuotaMath.formatISO8601Date(expiryDate),
                expires_in: decoded.expires_in
            )

            return AntigravityPayload(
                token: oauthToken,
                auth_method: "consumer",
                id_token_email: email
            )
        }

        throw lastError ?? AgentSwitchError.oauthFailed("Google OAuth token exchange failed.")
    }

    private func fetchGoogleUserEmail(accessToken: String) async -> String? {
        var req = URLRequest(url: config.userInfoURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let resp = try? await transport.send(req),
              (200..<300).contains(resp.statusCode),
              let json = (try? JSONSerialization.jsonObject(with: resp.body)) as? [String: Any] else {
            return nil
        }
        return json["email"] as? String
    }

    private func readCachedCredentials() -> OAuthClientCredentials? {
        lock.withLock { cachedCredentials }
    }

    private func writeCachedCredentials(_ creds: OAuthClientCredentials) {
        lock.withLock { cachedCredentials = creds }
    }

    private func cacheWorkingCredentials(_ creds: OAuthClientCredentials, writeToDisk: Bool) {
        writeCachedCredentials(creds)

        if writeToDisk {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            if var data = try? encoder.encode(creds) {
                data.append(contentsOf: "\n".utf8)
                try? AtomicFileWriter.writeAtomic(data, to: config.oauthConfigURL, permissions: 0o600)
            }
        }
    }

    private func readCachedOAuthConfig(from url: URL) -> OAuthClientCredentials? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(OAuthClientCredentials.self, from: data),
              !decoded.clientId.trimmingCharacters(in: .whitespaces).isEmpty,
              !decoded.clientSecret.trimmingCharacters(in: .whitespaces).isEmpty else {
            return nil
        }
        return OAuthClientCredentials(
            clientId: decoded.clientId.trimmingCharacters(in: .whitespaces),
            clientSecret: decoded.clientSecret.trimmingCharacters(in: .whitespaces)
        )
    }

    private func parseOAuthError(_ response: HTTPResponse) -> (code: String, message: String) {
        if let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] {
            let code = json["error"] as? String ?? ""
            let msg = (json["error_description"] as? String) ?? (code.isEmpty ? "HTTP \(response.statusCode)" : code)
            return (code, msg)
        }
        let text = String(data: response.body, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ("", text?.isEmpty == false ? text! : "HTTP \(response.statusCode)")
    }

    private static func uniqueMatches(pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var seen = Set<String>()
        var results: [String] = []
        for m in matches {
            let value = nsText.substring(with: m.range)
            if seen.insert(value).inserted {
                results.append(value)
            }
        }
        return results
    }
}
