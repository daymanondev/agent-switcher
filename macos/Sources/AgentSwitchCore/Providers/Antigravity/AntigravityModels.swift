import Foundation

public struct OAuthToken: Codable, Sendable, Equatable {
    public var access_token: String
    public var token_type: String
    public var refresh_token: String
    public var expiry: String?
    public var expires_in: Int?

    public init(
        access_token: String,
        token_type: String = "Bearer",
        refresh_token: String,
        expiry: String? = nil,
        expires_in: Int? = nil
    ) {
        self.access_token = access_token
        self.token_type = token_type
        self.refresh_token = refresh_token
        self.expiry = expiry
        self.expires_in = expires_in
    }
}

public struct AntigravityPayload: Codable, Sendable, Equatable {
    public var token: OAuthToken
    public var auth_method: String?
    public var id_token_email: String?

    public init(token: OAuthToken, auth_method: String? = nil, id_token_email: String? = nil) {
        self.token = token
        self.auth_method = auth_method
        self.id_token_email = id_token_email
    }
}

public struct GoogleTokenRefreshResponse: Codable, Sendable {
    public let access_token: String
    public let expires_in: Int
    public let token_type: String?
    public let scope: String?
    public let id_token: String?
    public let refresh_token: String?
}

public struct CloudCodeTierInfo: Codable, Sendable {
    public let id: String
    public let name: String
    public let description: String?
    public let isDefault: Bool?
}

public struct CloudCodeIneligibleTier: Codable, Sendable {
    public let tierId: String
    public let tierName: String
    public let reasonCode: String?
    public let reasonMessage: String?
}

public struct LoadCodeAssistResponse: Codable, Sendable {
    public let cloudaicompanionProject: String?
    public let currentTier: CloudCodeTierInfo?
    public let paidTier: CloudCodeTierInfo?
    public let allowedTiers: [CloudCodeTierInfo]?
    public let ineligibleTiers: [CloudCodeIneligibleTier]?

    public init(
        cloudaicompanionProject: String? = nil,
        currentTier: CloudCodeTierInfo? = nil,
        paidTier: CloudCodeTierInfo? = nil,
        allowedTiers: [CloudCodeTierInfo]? = nil,
        ineligibleTiers: [CloudCodeIneligibleTier]? = nil
    ) {
        self.cloudaicompanionProject = cloudaicompanionProject
        self.currentTier = currentTier
        self.paidTier = paidTier
        self.allowedTiers = allowedTiers
        self.ineligibleTiers = ineligibleTiers
    }
}

public struct RawQuotaSummaryBucket: Codable, Sendable {
    public let bucketId: String?
    public let displayName: String?
    public let description: String?
    public let window: String?
    public let remainingFraction: Double?
    public let remainingAmount: Double?
    public let disabled: Bool?
    public let resetTime: String?
}

public struct RawQuotaSummaryGroup: Codable, Sendable {
    public let displayName: String?
    public let description: String?
    public let buckets: [RawQuotaSummaryBucket]?
}

public struct RetrieveUserQuotaSummaryResponse: Codable, Sendable {
    public let groups: [RawQuotaSummaryGroup]?
    public let buckets: [RawQuotaSummaryBucket]?

    public init(groups: [RawQuotaSummaryGroup]? = nil, buckets: [RawQuotaSummaryBucket]? = nil) {
        self.groups = groups
        self.buckets = buckets
    }
}

public struct RawUserQuotaBucket: Codable, Sendable {
    public let modelId: String?
    public let tokenType: String?
    public let remainingFraction: Double?
    public let remainingAmount: Double?
    public let resetTime: String?
}

public struct RetrieveUserQuotaResponse: Codable, Sendable {
    public let buckets: [RawUserQuotaBucket]?

    public init(buckets: [RawUserQuotaBucket]? = nil) {
        self.buckets = buckets
    }
}
