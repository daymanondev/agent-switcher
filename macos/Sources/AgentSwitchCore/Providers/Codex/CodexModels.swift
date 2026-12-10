import Foundation

public struct CodexTokens: Codable, Sendable, Equatable {
    public var id_token: String?
    public var access_token: String
    public var refresh_token: String?
    public var account_id: String?

    public init(
        id_token: String? = nil,
        access_token: String,
        refresh_token: String? = nil,
        account_id: String? = nil
    ) {
        self.id_token = id_token
        self.access_token = access_token
        self.refresh_token = refresh_token
        self.account_id = account_id
    }
}

public struct CodexAuthPayload: Codable, Sendable, Equatable {
    public var auth_mode: String?
    public var OPENAI_API_KEY: String?
    public var tokens: CodexTokens?
    public var last_refresh: String?

    public init(
        auth_mode: String? = nil,
        OPENAI_API_KEY: String? = nil,
        tokens: CodexTokens? = nil,
        last_refresh: String? = nil
    ) {
        self.auth_mode = auth_mode
        self.OPENAI_API_KEY = OPENAI_API_KEY
        self.tokens = tokens
        self.last_refresh = last_refresh
    }

    public var isAPIKeyMode: Bool {
        if let key = OPENAI_API_KEY, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return tokens == nil || auth_mode == "apikey"
        }
        return false
    }

    public var decodedIdentity: CodexJWTIdentity {
        CodexJWTIdentity.extract(from: self)
    }

    /// Encode with explicit nulls preserved so `~/.codex/auth.json` matches Codex CLI's exact schema.
    public func encodeAuthJSON() throws -> Data {
        var dict: [String: Any] = [:]
        dict["auth_mode"] = auth_mode as Any? ?? NSNull()
        dict["OPENAI_API_KEY"] = OPENAI_API_KEY as Any? ?? NSNull()
        if let tokens {
            var tokenDict: [String: Any] = [
                "access_token": tokens.access_token
            ]
            if let idToken = tokens.id_token { tokenDict["id_token"] = idToken }
            if let refreshToken = tokens.refresh_token { tokenDict["refresh_token"] = refreshToken }
            if let accountId = tokens.account_id { tokenDict["account_id"] = accountId }
            dict["tokens"] = tokenDict
        } else {
            dict["tokens"] = NSNull()
        }
        dict["last_refresh"] = last_refresh as Any? ?? NSNull()
        return try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
    }
}

public struct CodexJWTIdentity: Sendable, Equatable {
    public let email: String?
    public let name: String?
    public let planType: String?
    public let accountId: String?
    public let accessTokenExpiresAt: Date?

    public init(
        email: String? = nil,
        name: String? = nil,
        planType: String? = nil,
        accountId: String? = nil,
        accessTokenExpiresAt: Date? = nil
    ) {
        self.email = email
        self.name = name
        self.planType = planType
        self.accountId = accountId
        self.accessTokenExpiresAt = accessTokenExpiresAt
    }

    public static func extract(from payload: CodexAuthPayload) -> CodexJWTIdentity {
        let idClaims = payload.tokens?.id_token.flatMap { JWTDecoder.decodePayload($0) }
        let accessClaims = payload.tokens.flatMap { JWTDecoder.decodePayload($0.access_token) }

        let email = (idClaims?["email"] as? String) ?? (accessClaims?["email"] as? String)
        let name = idClaims?["name"] as? String

        let idAuth = idClaims?["https://api.openai.com/auth"] as? [String: Any]
        let accessAuth = accessClaims?["https://api.openai.com/auth"] as? [String: Any]

        let planType = (idAuth?["chatgpt_plan_type"] as? String)
            ?? (accessAuth?["chatgpt_plan_type"] as? String)
        let accountId = payload.tokens?.account_id
            ?? (idAuth?["chatgpt_account_id"] as? String)
            ?? (accessAuth?["chatgpt_account_id"] as? String)

        var expiresAt: Date?
        if let exp = accessClaims?["exp"] as? TimeInterval {
            expiresAt = Date(timeIntervalSince1970: exp)
        } else if let expInt = accessClaims?["exp"] as? Int {
            expiresAt = Date(timeIntervalSince1970: TimeInterval(expInt))
        }

        return CodexJWTIdentity(
            email: email,
            name: name,
            planType: planType,
            accountId: accountId,
            accessTokenExpiresAt: expiresAt
        )
    }
}

public struct CodexOAuthTokenResponse: Codable, Sendable {
    public let access_token: String
    public let refresh_token: String?
    public let id_token: String?
    public let token_type: String?
    public let expires_in: Int?
}

public struct CodexUsageWindowRaw: Codable, Sendable {
    public let used_percent: Double?
    public let limit_window_seconds: Int?
    public let reset_after_seconds: Int?
    public let reset_at: TimeInterval?
}

public struct CodexRateLimitRaw: Codable, Sendable {
    public let allowed: Bool?
    public let limit_reached: Bool?
    public let primary_window: CodexUsageWindowRaw?
    public let secondary_window: CodexUsageWindowRaw?
}

public struct CodexSpendLimitRaw: Codable, Sendable {
    public let unit: String?
    public let limit: String?
    public let used: String?
    public let remaining: String?
    public let used_percent: Double?
    public let remaining_percent: Double?
    public let reset_after_seconds: Int?
    public let reset_at: TimeInterval?
}

public struct CodexSpendControlRaw: Codable, Sendable {
    public let reached: Bool?
    public let individual_limit: CodexSpendLimitRaw?
}

public struct CodexCreditsRaw: Codable, Sendable {
    public let has_credits: Bool?
    public let unlimited: Bool?
    public let overage_limit_reached: Bool?
}

public struct CodexUsageResponse: Codable, Sendable {
    public let user_id: String?
    public let account_id: String?
    public let email: String?
    public let plan_type: String?
    public let rate_limit: CodexRateLimitRaw?
    public let spend_control: CodexSpendControlRaw?
    public let credits: CodexCreditsRaw?

    public init(
        user_id: String? = nil,
        account_id: String? = nil,
        email: String? = nil,
        plan_type: String? = nil,
        rate_limit: CodexRateLimitRaw? = nil,
        spend_control: CodexSpendControlRaw? = nil,
        credits: CodexCreditsRaw? = nil
    ) {
        self.user_id = user_id
        self.account_id = account_id
        self.email = email
        self.plan_type = plan_type
        self.rate_limit = rate_limit
        self.spend_control = spend_control
        self.credits = credits
    }
}
