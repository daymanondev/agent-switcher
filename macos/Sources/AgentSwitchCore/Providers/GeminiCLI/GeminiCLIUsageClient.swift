import Foundation

public final class GeminiCLIUsageClient: @unchecked Sendable {
    public static let defaultBaseURL = URL(string: "https://cloudcode-pa.googleapis.com")!
    public static let defaultUserAgent = "GeminiCLI/0.1.22 (darwin; arm64)"

    private let baseURL: URL
    private let userAgent: String
    private let transport: HTTPTransport
    private let oauthService: GeminiCLIOAuthService
    private let timeoutSeconds: TimeInterval

    public init(
        baseURL: URL? = nil,
        userAgent: String? = nil,
        transport: HTTPTransport = URLSessionHTTPTransport(),
        oauthService: GeminiCLIOAuthService? = nil,
        timeoutSeconds: TimeInterval = 10
    ) {
        let env = ProcessInfo.processInfo.environment
        self.baseURL = baseURL
            ?? env["GEMINI_CLI_API_BASE_URL"].flatMap(URL.init(string:))
            ?? Self.defaultBaseURL
        self.userAgent = userAgent ?? env["GEMINI_CLI_USER_AGENT"] ?? Self.defaultUserAgent
        self.transport = transport
        self.oauthService = oauthService ?? GeminiCLIOAuthService(transport: transport)
        self.timeoutSeconds = timeoutSeconds
    }

    public func fetchQuota(
        payload: GeminiCLIProfilePayload,
        onPayloadRefreshed: (@Sendable (GeminiCLIProfilePayload) async -> Void)? = nil
    ) async throws -> AccountQuota {
        var currentPayload = payload

        if oauthService.isAccessTokenExpired(currentPayload, bufferSeconds: 60),
           currentPayload.refresh_token?.isEmpty == false {
            let refreshed = try await oauthService.refreshTokens(currentPayload)
            currentPayload = refreshed
            if let onPayloadRefreshed {
                await onPayloadRefreshed(refreshed)
            }
        }

        do {
            return try await performQuotaQuery(payload: currentPayload)
        } catch let error as AgentSwitchError {
            if case .apiError(_, let status) = error, status == 401,
               currentPayload.refresh_token?.isEmpty == false {
                let refreshed = try await oauthService.refreshTokens(currentPayload)
                if let onPayloadRefreshed {
                    await onPayloadRefreshed(refreshed)
                }
                return try await performQuotaQuery(payload: refreshed)
            }
            throw error
        }
    }

    private func performQuotaQuery(payload: GeminiCLIProfilePayload) async throws -> AccountQuota {
        let loadBody: [String: Any] = [
            "metadata": [
                "ideType": "GEMINI_CLI",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ]
        ]

        let loadResp: LoadCodeAssistResponse = try await postJSON(
            endpoint: "/v1internal:loadCodeAssist",
            body: loadBody,
            accessToken: payload.access_token
        )

        let project = loadResp.cloudaicompanionProject ?? ""
        let quotaResp: RetrieveUserQuotaResponse = try await postJSON(
            endpoint: "/v1internal:retrieveUserQuota",
            body: project.isEmpty ? [:] : ["project": project],
            accessToken: payload.access_token
        )

        return Self.normalizeQuota(
            loadResponse: loadResp,
            quotaResponse: quotaResp,
            email: payload.resolvedEmail
        )
    }

    public static func normalizeQuota(
        loadResponse: LoadCodeAssistResponse,
        quotaResponse: RetrieveUserQuotaResponse,
        email: String?,
        now: Date = Date()
    ) -> AccountQuota {
        let buckets = quotaResponse.buckets ?? []

        let proBuckets = buckets.filter { ($0.modelId ?? "").lowercased().contains("pro") }
        let flashBuckets = buckets.filter { ($0.modelId ?? "").lowercased().contains("flash") }

        let proWindow = aggregateBucketGroup(
            id: "gemini-cli-pro",
            label: "Gemini Pro",
            buckets: proBuckets.isEmpty ? buckets : proBuckets,
            now: now
        )
        let flashWindow = aggregateBucketGroup(
            id: "gemini-cli-flash",
            label: "Gemini Flash",
            buckets: flashBuckets,
            now: now
        )

        let tierId = loadResponse.currentTier?.id ?? "standard-tier"
        let tierDisplay = formatTierName(
            tierId: tierId,
            rawName: loadResponse.currentTier?.name
        )

        let primaryFrac = proWindow?.remainingFraction
        let secondaryFrac = flashWindow?.remainingFraction
        let isUsable: Bool = {
            if let p = primaryFrac, p <= 0 { return false }
            if let s = secondaryFrac, s <= 0 { return false }
            return primaryFrac != nil || secondaryFrac != nil
        }()

        let overallScore: Double = {
            if !isUsable { return 0 }
            switch (primaryFrac, secondaryFrac) {
            case let (p?, s?):
                return (0.65 * p + 0.35 * s) * 100.0
            case let (p?, nil):
                return p * 100.0
            case let (nil, s?):
                return s * 100.0
            case (nil, nil):
                return 0
            }
        }()

        return AccountQuota(
            tierId: tierId,
            tierDisplayName: tierDisplay,
            isPaidTier: tierId != "free-tier",
            isUsable: isUsable,
            isApiKey: false,
            primaryWindow: proWindow,
            secondaryWindow: flashWindow,
            extraWindows: [],
            overallScore: overallScore,
            fetchedAt: now
        )
    }

    private static func aggregateBucketGroup(
        id: String,
        label: String,
        buckets: [RawUserQuotaBucket],
        now: Date
    ) -> QuotaWindow? {
        guard !buckets.isEmpty else { return nil }

        let fractions = buckets.compactMap { $0.remainingFraction }.map(QuotaMath.clampFraction)
        guard let minFraction = fractions.min() else { return nil }

        let earliestReset = buckets
            .compactMap { QuotaMath.parseISO8601Date($0.resetTime) }
            .min()
        let countdown = earliestReset.map { QuotaMath.formatCountdown(resetDate: $0, now: now) } ?? "unknown"

        return QuotaWindow(
            id: id,
            label: label,
            remainingFraction: minFraction,
            percentage: QuotaMath.fractionToPercentage(minFraction),
            resetTime: earliestReset,
            humanCountdown: countdown,
            disabled: false
        )
    }

    private static func formatTierName(tierId: String, rawName: String?) -> String {
        if let rawName, !rawName.isEmpty {
            return rawName
        }
        switch tierId {
        case "free-tier": return "Gemini Free"
        case "legacy-tier": return "Gemini Legacy"
        case "standard-tier": return "Gemini Standard"
        case "g1-pro-tier": return "Google AI Pro"
        case "g1-ultra-tier": return "Google AI Ultra"
        default: return tierId
        }
    }

    private func postJSON<T: Decodable>(
        endpoint: String,
        body: [String: Any],
        accessToken: String
    ) async throws -> T {
        let url = baseURL.appendingPathComponent(endpoint.hasPrefix("/") ? String(endpoint.dropFirst()) : endpoint)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let response = try await transport.send(request)
        guard (200..<300).contains(response.statusCode) else {
            let text = String(data: response.body, encoding: .utf8) ?? ""
            throw AgentSwitchError.apiError(
                message: "Gemini CLI CloudCode HTTP \(response.statusCode): \(text.prefix(200))",
                statusCode: response.statusCode
            )
        }
        return try JSONDecoder().decode(T.self, from: response.body)
    }
}
