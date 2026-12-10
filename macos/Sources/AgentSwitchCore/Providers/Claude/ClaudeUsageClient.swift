import Foundation

public final class ClaudeUsageClient: @unchecked Sendable {
    public static let defaultUsageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    private let usageURL: URL
    private let transport: HTTPTransport
    private let oauthService: ClaudeOAuthService
    private let timeoutSeconds: TimeInterval

    public init(
        usageURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: ClaudeOAuthService? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        let envURL = ProcessInfo.processInfo.environment["CLAUDE_USAGE_URL"]
        self.usageURL = usageURL ?? envURL.flatMap(URL.init(string:)) ?? Self.defaultUsageURL
        self.transport = transport
        self.oauthService = oauthService ?? ClaudeOAuthService(transport: transport)
        self.timeoutSeconds = timeoutSeconds
    }

    public func fetchUsage(
        payload: ClaudeProfilePayload,
        onPayloadRefreshed: (@Sendable (ClaudeProfilePayload) async -> Void)? = nil
    ) async throws -> ClaudeUsageResponse {
        var currentPayload = payload

        if oauthService.isAccessTokenExpired(currentPayload, bufferSeconds: 60),
           currentPayload.claudeAiOauth.refreshToken?.isEmpty == false {
            let refreshed = try await oauthService.refreshTokens(currentPayload)
            currentPayload = refreshed
            if let onPayloadRefreshed {
                await onPayloadRefreshed(refreshed)
            }
        }

        return try await requestUsage(
            payload: currentPayload,
            isRetry: false,
            onPayloadRefreshed: onPayloadRefreshed
        )
    }

    private func requestUsage(
        payload: ClaudeProfilePayload,
        isRetry: Bool,
        onPayloadRefreshed: (@Sendable (ClaudeProfilePayload) async -> Void)?
    ) async throws -> ClaudeUsageResponse {
        let accessToken = payload.claudeAiOauth.accessToken
        guard !accessToken.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing Claude accessToken.")
        }

        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("claude-code/2.1.331", forHTTPHeaderField: "User-Agent")

        let response = try await transport.send(request)

        if response.statusCode == 401 {
            if !isRetry, payload.claudeAiOauth.refreshToken?.isEmpty == false {
                let refreshed = try await oauthService.refreshTokens(payload)
                if let onPayloadRefreshed {
                    await onPayloadRefreshed(refreshed)
                }
                return try await requestUsage(
                    payload: refreshed,
                    isRetry: true,
                    onPayloadRefreshed: onPayloadRefreshed
                )
            }
            throw AgentSwitchError.apiError(
                message: "401 Unauthorized from Claude usage API",
                statusCode: 401
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            let bodyText = String(data: response.body, encoding: .utf8) ?? ""
            throw AgentSwitchError.apiError(
                message: "Claude usage API returned HTTP \(response.statusCode): \(bodyText.prefix(200))",
                statusCode: response.statusCode
            )
        }

        return try JSONDecoder().decode(ClaudeUsageResponse.self, from: response.body)
    }
}
