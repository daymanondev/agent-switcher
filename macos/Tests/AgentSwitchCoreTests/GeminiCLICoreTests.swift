import XCTest
@testable import AgentSwitchCore

final class GeminiCLICoreTests: XCTestCase {
    func testGeminiCLIQuotaNormalizationProAndFlash() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let load = LoadCodeAssistResponse(
            cloudaicompanionProject: "proj-1",
            currentTier: CloudCodeTierInfo(
                id: "standard-tier",
                name: "Gemini Code Assist Standard",
                description: nil,
                isDefault: nil
            ),
            paidTier: nil,
            allowedTiers: nil,
            ineligibleTiers: nil
        )
        let quotaResp = RetrieveUserQuotaResponse(buckets: [
            RawUserQuotaBucket(
                modelId: "gemini-2.5-pro",
                tokenType: nil,
                remainingFraction: 0.70,
                remainingAmount: nil,
                resetTime: "2023-11-15T00:00:00Z"
            ),
            RawUserQuotaBucket(
                modelId: "gemini-2.5-flash",
                tokenType: nil,
                remainingFraction: 0.90,
                remainingAmount: nil,
                resetTime: "2023-11-15T01:00:00Z"
            ),
        ])

        let normalized = GeminiCLIUsageClient.normalizeQuota(
            loadResponse: load,
            quotaResponse: quotaResp,
            email: "cli@example.com",
            now: now
        )
        XCTAssertEqual(normalized.tierDisplayName, "Gemini Code Assist Standard")
        XCTAssertEqual(normalized.primaryWindow?.percentage, 70)
        XCTAssertEqual(normalized.secondaryWindow?.percentage, 90)
        XCTAssertEqual(normalized.overallScore, 77.0, accuracy: 0.01) // 0.65*70 + 0.35*90 = 77
        XCTAssertTrue(normalized.isUsable)
    }

    func testGeminiCLIProviderSaveSwitchRefreshAndScriptDiscovery() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-cli-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let profilesDir = tempDir.appendingPathComponent("profiles")
        let profileStore = FileProfileStore(baseDirectoryURL: profilesDir)

        let oauthCredsURL = tempDir.appendingPathComponent("oauth_creds.json")
        let googleAccountsURL = tempDir.appendingPathComponent("google_accounts.json")
        let oauthScriptURL = tempDir.appendingPathComponent("oauth2.js")
        let cachedOAuthURL = tempDir.appendingPathComponent("gemini-oauth.json")

        let mockClientId = "999999999999-mockclient0001mockcl00." + "apps.googleusercontent.com"
        let mockClientSecret = "GOCSPX-" + "mockSecretGeminiCli012345678"
        try """
        const OAUTH_CLIENT_ID = '\(mockClientId)';
        const OAUTH_CLIENT_SECRET = '\(mockClientSecret)';
        """.write(to: oauthScriptURL, atomically: true, encoding: .utf8)

        let futureMs = Int64((Date().timeIntervalSince1970 + 3600) * 1000)
        let expiredMs = Int64((Date().timeIntervalSince1970 - 300) * 1000)

        try """
        {
          "access_token": "ya29.active-work",
          "refresh_token": "1//refresh-work",
          "token_type": "Bearer",
          "expiry_date": \(futureMs)
        }
        """.write(to: oauthCredsURL, atomically: true, encoding: .utf8)

        try """
        {
          "active": "work@example.com",
          "old": []
        }
        """.write(to: googleAccountsURL, atomically: true, encoding: .utf8)

        let personalPayload = GeminiCLIProfilePayload(
            access_token: "ya29.expired-personal",
            refresh_token: "1//refresh-personal",
            scope: "openid",
            token_type: "Bearer",
            expiry_date: expiredMs,
            email: "personal@example.com"
        )
        try profileStore.save(personalPayload, provider: .gemini, alias: "personal")

        let transport = MockHTTPTransport { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("oauth2.googleapis.com/token") {
                let body = """
                {
                  "access_token": "ya29.refreshed-personal",
                  "expires_in": 3600,
                  "token_type": "Bearer"
                }
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            if url.contains(":loadCodeAssist") {
                let body = """
                {
                  "currentTier": { "id": "standard-tier", "name": "Gemini Standard" },
                  "cloudaicompanionProject": "proj-1"
                }
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            if url.contains(":retrieveUserQuota") {
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                let proFrac = auth.contains("refreshed-personal") ? 0.95 : 0.30
                let body = """
                {
                  "buckets": [
                    { "modelId": "gemini-2.5-pro", "remainingFraction": \(proFrac), "resetTime": "2026-12-11T00:00:00Z" },
                    { "modelId": "gemini-2.5-flash", "remainingFraction": 0.90, "resetTime": "2026-12-11T00:00:00Z" }
                  ]
                }
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            XCTFail("Unexpected URL: \(url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }

        let oauthService = GeminiCLIOAuthService(
            transport: transport,
            config: GeminiCLIOAuthConfig(
                oauth2ScriptURL: oauthScriptURL,
                oauthConfigURL: cachedOAuthURL
            )
        )
        let usageClient = GeminiCLIUsageClient(transport: transport, oauthService: oauthService)
        let provider = GeminiCLIProvider(
            profileStore: profileStore,
            oauthCredsURL: oauthCredsURL,
            googleAccountsURL: googleAccountsURL,
            transport: transport,
            oauthService: oauthService,
            usageClient: usageClient
        )

        let savedWork = try await provider.saveActiveProfile(alias: "work", force: false)
        XCTAssertEqual(savedWork.email, "work@example.com")
        XCTAssertTrue(savedWork.isActive)

        let savedWorkURL = profilesDir.appendingPathComponent("gemini").appendingPathComponent("work.json")
        let savedWorkAttrs = try FileManager.default.attributesOfItem(atPath: savedWorkURL.path)
        XCTAssertEqual((savedWorkAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let best = try await provider.switchToBest()
        XCTAssertEqual(best.alias, "personal")

        let accountsData = try Data(contentsOf: googleAccountsURL)
        let accounts = try JSONDecoder().decode(GeminiGoogleAccountsFile.self, from: accountsData)
        XCTAssertEqual(accounts.active, "personal@example.com")
        XCTAssertEqual(accounts.old ?? [], ["work@example.com"])

        // Verify discovered OAuth credentials were cached to gemini-oauth.json
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedOAuthURL.path))
    }

    func testGeminiCLIRemoteSignInRelaysLoginLinkAndCallback() async throws {
        let transport = MockHTTPTransport { request in
            switch request.url?.absoluteString {
            case "https://oauth2.googleapis.com/token":
                return HTTPResponse(statusCode: 200, body: TestRequestHelpers.jsonBody([
                    "access_token": "relay-access",
                    "refresh_token": "relay-refresh",
                    "expires_in": 3600,
                    "scope": GeminiCLIOAuthService.defaultScopes,
                ]))
            case "https://www.googleapis.com/oauth2/v2/userinfo":
                return HTTPResponse(statusCode: 200, body: TestRequestHelpers.jsonBody(["email": "relay@gmail.com"]))
            default:
                XCTFail("Unexpected URL: \(request.url?.absoluteString ?? "")")
                return HTTPResponse(statusCode: 500, body: Data())
            }
        }
        let browser = MockBrowserOpener()
        let service = GeminiCLIOAuthService(
            transport: transport,
            browserOpener: browser,
            config: GeminiCLIOAuthConfig(
                clientId: "1071006060591-relaytest.apps.googleusercontent.com",
                clientSecret: "GOCSPX-relaytestsecret000000000000000"
            )
        )

        let (pending, state, authTask) = try await startRemoteSignIn(browser: browser) { report in
            try await service.authenticateViaBrowser(options: .remote, onPendingSignIn: report)
        }

        XCTAssertThrowsError(try pending.submit(callbackURL: "\(pending.redirectURI)?code=x&state=wrong"))
        try pending.submit(callbackURL: "\(pending.redirectURI)?code=relayed-code&state=\(state)")

        let payload = try await authTask.value
        XCTAssertEqual(payload.refresh_token, "relay-refresh")
        XCTAssertEqual(payload.email, "relay@gmail.com")

        let form = TestRequestHelpers.formFields(ofBody: transport.recordedRequests[0].httpBody)
        XCTAssertEqual(form["code"], "relayed-code")
        XCTAssertEqual(form["redirect_uri"], pending.redirectURI)
        XCTAssertEqual(
            TestRequestHelpers.codeChallenge(forVerifier: form["code_verifier"] ?? ""),
            TestRequestHelpers.query(of: pending.authorizationURL)["code_challenge"]
        )
    }
}
