import Foundation

public struct GeminiCLIOAuthCreds: Codable, Sendable, Equatable {
    public var access_token: String
    public var refresh_token: String?
    public var scope: String?
    public var token_type: String?
    public var id_token: String?
    public var expiry_date: Int64?

    public init(
        access_token: String,
        refresh_token: String? = nil,
        scope: String? = nil,
        token_type: String? = nil,
        id_token: String? = nil,
        expiry_date: Int64? = nil
    ) {
        self.access_token = access_token
        self.refresh_token = refresh_token
        self.scope = scope
        self.token_type = token_type
        self.id_token = id_token
        self.expiry_date = expiry_date
    }

    public func isExpired(now: Date = Date(), bufferSeconds: TimeInterval = 60) -> Bool {
        guard !access_token.isEmpty else { return true }
        guard let expiry_date else { return false }
        let expiryDate = Date(timeIntervalSince1970: TimeInterval(expiry_date) / 1000.0)
        return expiryDate.timeIntervalSince(now) <= bufferSeconds
    }

    public var decodedEmail: String? {
        guard let id_token,
              let claims = JWTDecoder.decodePayload(id_token),
              let email = claims["email"] as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }
}

public struct GeminiCLIProfilePayload: Codable, Sendable, Equatable {
    public var access_token: String
    public var refresh_token: String?
    public var scope: String?
    public var token_type: String?
    public var id_token: String?
    public var expiry_date: Int64?
    public var email: String?

    public init(
        access_token: String,
        refresh_token: String? = nil,
        scope: String? = nil,
        token_type: String? = nil,
        id_token: String? = nil,
        expiry_date: Int64? = nil,
        email: String? = nil
    ) {
        self.access_token = access_token
        self.refresh_token = refresh_token
        self.scope = scope
        self.token_type = token_type
        self.id_token = id_token
        self.expiry_date = expiry_date
        self.email = email
    }

    public init(creds: GeminiCLIOAuthCreds, email: String?) {
        self.access_token = creds.access_token
        self.refresh_token = creds.refresh_token
        self.scope = creds.scope
        self.token_type = creds.token_type
        self.id_token = creds.id_token
        self.expiry_date = creds.expiry_date
        self.email = email ?? creds.decodedEmail
    }

    public var creds: GeminiCLIOAuthCreds {
        GeminiCLIOAuthCreds(
            access_token: access_token,
            refresh_token: refresh_token,
            scope: scope,
            token_type: token_type,
            id_token: id_token,
            expiry_date: expiry_date
        )
    }

    public var resolvedEmail: String? {
        email ?? creds.decodedEmail
    }
}

public struct GeminiGoogleAccountsFile: Codable, Sendable, Equatable {
    public var active: String?
    public var old: [String]?

    public init(active: String? = nil, old: [String]? = nil) {
        self.active = active
        self.old = old
    }
}
