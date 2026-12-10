import Foundation

public final class CodexUsageClient: @unchecked Sendable {
    public static let defaultUsageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    private let usageURL: URL
    private let transport: HTTPTransport
    private let oauthService: CodexOAuthService
    private let timeoutSeconds: TimeInterval

    public init(
        usageURL: URL? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: CodexOAuthService? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        let envURL = ProcessInfo.processInfo.environment["CODEX_USAGE_URL"]
        self.usageURL = usageURL ?? envURL.flatMap(URL.init(string:)) ?? Self.defaultUsageURL
        self.transport = transport
        self.oauthService = oauthService ?? CodexOAuthService(transport: transport)
        self.timeoutSeconds = timeoutSeconds
    }

    /// Fetches Codex usage limits, refreshing expired access tokens proactively or on 401.
    /// Invokes `onPayloadRefreshed` whenever tokens were refreshed so rotated refresh tokens are persisted.
    public func fetchUsage(
        payload: CodexAuthPayload,
        onPayloadRefreshed: (@Sendable (CodexAuthPayload) async -> Void)? = nil
    ) async throws -> CodexUsageResponse {
        var currentPayload = payload

        if oauthService.isAccessTokenExpired(currentPayload, bufferSeconds: 60),
           currentPayload.tokens?.refresh_token?.isEmpty == false {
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
        payload: CodexAuthPayload,
        isRetry: Bool,
        onPayloadRefreshed: (@Sendable (CodexAuthPayload) async -> Void)?
    ) async throws -> CodexUsageResponse {
        guard let tokens = payload.tokens, !tokens.access_token.isEmpty else {
            throw AgentSwitchError.tokenRefreshError("Missing Codex access_token.")
        }

        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(tokens.access_token)", forHTTPHeaderField: "Authorization")
        if let accountId = tokens.account_id ?? payload.decodedIdentity.accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        let response = try await transport.send(request)

        if response.statusCode == 401 {
            if !isRetry, tokens.refresh_token?.isEmpty == false {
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
            throw AgentSwitchError.apiError(message: "401 Unauthorized from Codex usage API", statusCode: 401)
        }

        guard (200..<300).contains(response.statusCode) else {
            let msg = parseErrorMessage(response)
            throw AgentSwitchError.apiError(message: msg, statusCode: response.statusCode)
        }

        do {
            return try JSONDecoder().decode(CodexUsageResponse.self, from: response.body)
        } catch {
            throw AgentSwitchError.apiError(
                message: "Failed to decode Codex usage response: \(error.localizedDescription)",
                statusCode: response.statusCode
            )
        }
    }

    private func parseErrorMessage(_ response: HTTPResponse) -> String {
        if let json = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] {
            if let detail = json["detail"] as? String { return detail }
            if let msg = json["message"] as? String { return msg }
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
        }
        return "Codex usage API failed with HTTP \(response.statusCode)"
    }
}
