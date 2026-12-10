import Foundation

public final class CloudCodeClient: @unchecked Sendable {
    public static let defaultBaseURL = URL(string: "https://daily-cloudcode-pa.googleapis.com")!
    public static let defaultUserAgent = "antigravity/1.5.25 darwin/arm64"

    private let baseURL: URL
    private let userAgent: String
    private let transport: HTTPTransport
    private let oauthService: AntigravityOAuthService
    private let timeoutSeconds: TimeInterval
    private let lock = NSLock()
    private var token: OAuthToken

    public init(
        token: OAuthToken,
        baseURL: URL? = nil,
        userAgent: String? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: AntigravityOAuthService? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        let env = ProcessInfo.processInfo.environment
        let envBase = env["AGY_API_BASE_URL"]
        let envUA = env["AGY_USER_AGENT"]
        self.baseURL = baseURL ?? envBase.flatMap(URL.init(string:)) ?? Self.defaultBaseURL
        self.userAgent = userAgent ?? envUA ?? Self.defaultUserAgent
        self.transport = transport
        self.oauthService = oauthService ?? AntigravityOAuthService(transport: transport)
        self.timeoutSeconds = timeoutSeconds
        self.token = token
    }

    public func loadCodeAssist() async throws -> LoadCodeAssistResponse {
        let body: [String: Any] = [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ]
        ]
        return try await postJSON(endpoint: "/v1internal:loadCodeAssist", body: body)
    }

    public func retrieveUserQuotaSummary(project: String) async throws -> RetrieveUserQuotaSummaryResponse {
        return try await postJSON(
            endpoint: "/v1internal:retrieveUserQuotaSummary",
            body: ["project": project]
        )
    }

    public func retrieveUserQuota(project: String) async throws -> RetrieveUserQuotaResponse {
        return try await postJSON(
            endpoint: "/v1internal:retrieveUserQuota",
            body: ["project": project]
        )
    }

    private func readToken() -> OAuthToken {
        lock.withLock { token }
    }

    private func writeToken(_ newToken: OAuthToken) {
        lock.withLock { token = newToken }
    }

    private func ensureFreshToken() async throws -> String {
        let current = readToken()

        guard !current.access_token.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("No access token available.")
        }

        if oauthService.isTokenExpired(current, bufferSeconds: 60), !current.refresh_token.isEmpty {
            let refreshed = try await oauthService.refreshOAuthToken(current)
            writeToken(refreshed)
            return refreshed.access_token
        }

        return current.access_token
    }

    private func postJSON<T: Decodable>(
        endpoint: String,
        body: [String: Any],
        isRetry: Bool = false
    ) async throws -> T {
        let accessToken = try await ensureFreshToken()
        let url = baseURL.appendingPathComponent(endpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/")))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let response = try await transport.send(request)

        if response.statusCode == 401 {
            let current = readToken()

            if !isRetry && !current.refresh_token.isEmpty {
                let refreshed = try await oauthService.refreshOAuthToken(current)
                writeToken(refreshed)
                return try await postJSON(endpoint: endpoint, body: body, isRetry: true)
            }
            throw AgentSwitchError.apiError(message: "401 Unauthorized from Cloud Code Assist API", statusCode: 401)
        }

        guard (200..<300).contains(response.statusCode) else {
            let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any]
            let errObj = json?["error"] as? [String: Any]
            let msg = errObj?["message"] as? String ?? "Cloud Code API failed with HTTP \(response.statusCode)"
            if response.statusCode == 403 {
                throw AgentSwitchError.apiError(message: msg, statusCode: 403)
            }
            if response.statusCode == 429 {
                throw AgentSwitchError.apiError(message: "Rate limit exceeded (HTTP 429)", statusCode: 429)
            }
            throw AgentSwitchError.apiError(message: msg, statusCode: response.statusCode)
        }

        do {
            return try JSONDecoder().decode(T.self, from: response.body)
        } catch {
            throw AgentSwitchError.apiError(
                message: "Failed to decode Cloud Code response: \(error.localizedDescription)",
                statusCode: response.statusCode
            )
        }
    }
}
