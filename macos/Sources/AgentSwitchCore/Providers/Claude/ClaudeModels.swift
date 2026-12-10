import Foundation

public struct ClaudeOAuthData: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Int64?
    public var refreshTokenExpiresAt: Int64?
    public var scopes: [String]?
    public var subscriptionType: String?
    public var rateLimitTier: String?

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Int64? = nil,
        refreshTokenExpiresAt: Int64? = nil,
        scopes: [String]? = nil,
        subscriptionType: String? = nil,
        rateLimitTier: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.refreshTokenExpiresAt = refreshTokenExpiresAt
        self.scopes = scopes
        self.subscriptionType = subscriptionType
        self.rateLimitTier = rateLimitTier
    }

    public func isExpired(now: Date = Date(), bufferSeconds: TimeInterval = 60) -> Bool {
        guard !accessToken.isEmpty else { return true }
        guard let expiresAt else { return false }
        let expiryDate = Date(timeIntervalSince1970: TimeInterval(expiresAt) / 1000.0)
        return expiryDate.timeIntervalSince(now) <= bufferSeconds
    }
}

public struct ClaudeProfilePayload: Codable, Sendable, Equatable {
    public var claudeAiOauth: ClaudeOAuthData
    public var email: String?
    public var displayName: String?
    public var organizationUuid: String?
    public var accountUuid: String?

    public init(
        claudeAiOauth: ClaudeOAuthData,
        email: String? = nil,
        displayName: String? = nil,
        organizationUuid: String? = nil,
        accountUuid: String? = nil
    ) {
        self.claudeAiOauth = claudeAiOauth
        self.email = email
        self.displayName = displayName
        self.organizationUuid = organizationUuid
        self.accountUuid = accountUuid
    }
}

public struct ClaudeOAuthAccountMetadata: Codable, Sendable, Equatable {
    public var accountUuid: String?
    public var emailAddress: String?
    public var organizationUuid: String?
    public var displayName: String?

    public init(
        accountUuid: String? = nil,
        emailAddress: String? = nil,
        organizationUuid: String? = nil,
        displayName: String? = nil
    ) {
        self.accountUuid = accountUuid
        self.emailAddress = emailAddress
        self.organizationUuid = organizationUuid
        self.displayName = displayName
    }
}

public struct ClaudeOAuthTokenResponse: Codable, Sendable {
    public struct AccountInfo: Codable, Sendable {
        public let uuid: String?
        public let email_address: String?
    }

    public struct OrganizationInfo: Codable, Sendable {
        public let uuid: String?
        public let name: String?
    }

    public let access_token: String
    public let refresh_token: String?
    public let token_type: String?
    public let expires_in: Int?
    public let scope: String?
    public let account: AccountInfo?
    public let organization: OrganizationInfo?
}

public struct ClaudeUsageWindowRaw: Codable, Sendable {
    public let utilization: Double?
    public let resets_at: String?

    public init(utilization: Double? = nil, resets_at: String? = nil) {
        self.utilization = utilization
        self.resets_at = resets_at
    }
}

public struct ClaudeUsageResponse: Codable, Sendable {
    public let five_hour: ClaudeUsageWindowRaw?
    public let seven_day: ClaudeUsageWindowRaw?
    public let seven_day_sonnet: ClaudeUsageWindowRaw?
    public let seven_day_opus: ClaudeUsageWindowRaw?

    public init(
        five_hour: ClaudeUsageWindowRaw? = nil,
        seven_day: ClaudeUsageWindowRaw? = nil,
        seven_day_sonnet: ClaudeUsageWindowRaw? = nil,
        seven_day_opus: ClaudeUsageWindowRaw? = nil
    ) {
        self.five_hour = five_hour
        self.seven_day = seven_day
        self.seven_day_sonnet = seven_day_sonnet
        self.seven_day_opus = seven_day_opus
    }
}
