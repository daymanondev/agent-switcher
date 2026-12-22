import XCTest
@testable import AgentSwitchCore

final class CodexCoreTests: XCTestCase {
    func testCodexJWTExtractionAndAuthJSONEncoding() throws {
        let idToken = TestFixtures.makeJWT(claims: [
            "email": "dev@example.com",
            "name": "Dev User",
            "https://api.openai.com/auth": [
                "chatgpt_plan_type": "plus",
                "chatgpt_account_id": "acct_12345"
            ]
        ])
        let accessToken = TestFixtures.makeJWT(claims: [
            "exp": Int(Date().addingTimeInterval(3600).timeIntervalSince1970)
        ])

        let payload = CodexAuthPayload(
            auth_mode: "chatgpt",
            OPENAI_API_KEY: nil,
            tokens: CodexTokens(
                id_token: idToken,
                access_token: accessToken,
                refresh_token: "rt_initial",
                account_id: "acct_12345"
            ),
            last_refresh: "2026-12-10T10:00:00.000Z"
        )

        let identity = payload.decodedIdentity
        XCTAssertEqual(identity.email, "dev@example.com")
        XCTAssertEqual(identity.planType, "plus")
        XCTAssertEqual(identity.accountId, "acct_12345")

        let jsonData = try payload.encodeAuthJSON()
        let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
        XCTAssertEqual(obj?["auth_mode"] as? String, "chatgpt")
        XCTAssertTrue(obj?["OPENAI_API_KEY"] is NSNull)
    }

    func testCodexUsageNormalizationAndScoring() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let usage = CodexUsageResponse(
            user_id: "u1",
            account_id: "acct_1",
            email: "plus@example.com",
            plan_type: "plus",
            rate_limit: CodexRateLimitRaw(
                allowed: true,
                limit_reached: false,
                primary_window: CodexUsageWindowRaw(
                    used_percent: 25,
                    limit_window_seconds: 18000,
                    reset_after_seconds: 7200,
                    reset_at: now.addingTimeInterval(7200).timeIntervalSince1970
                ),
                secondary_window: CodexUsageWindowRaw(
                    used_percent: 40,
                    limit_window_seconds: 604800,
                    reset_after_seconds: 172800,
                    reset_at: now.addingTimeInterval(172800).timeIntervalSince1970
                )
            )
        )

        let quota = CodexQuotaNormalizer.normalize(usage: usage, fallbackPlan: "free", now: now)
        XCTAssertEqual(quota.tierDisplayName, "Plus")
        XCTAssertTrue(quota.isPaidTier)
        XCTAssertTrue(quota.isUsable)
        XCTAssertEqual(quota.primaryWindow?.percentage, 75)
        XCTAssertEqual(quota.secondaryWindow?.percentage, 60)
        // 60*0.75 + 40*0.60 + 5 = 45 + 24 + 5 = 74.0
        XCTAssertEqual(quota.overallScore, 74.0, accuracy: 0.001)

        // API key acts as fallback (15.0) above exhausted subscription (<5%)
        let apiKeyQuota = CodexQuotaNormalizer.apiKeyQuota(now: now)
        XCTAssertEqual(apiKeyQuota.overallScore, 15.0)
        XCTAssertTrue(apiKeyQuota.isApiKey)
    }

    func testCodexBusinessSpendControlNormalization() throws {
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        let json = """
        {
          "plan_type": "business",
          "rate_limit": null,
          "spend_control": {
            "reached": false,
            "individual_limit": {
              "unit": "credit",
              "limit": "16000",
              "used": "8735.5",
              "remaining": "7264.5",
              "used_percent": 55,
              "remaining_percent": 45,
              "reset_after_seconds": 86400
            }
          }
        }
        """
        let decoded = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
        let quota = CodexQuotaNormalizer.normalize(usage: decoded, fallbackPlan: "business", now: now)

        XCTAssertEqual(quota.tierDisplayName, "Business")
        XCTAssertTrue(quota.isPaidTier)
        XCTAssertTrue(quota.isUsable)
        XCTAssertEqual(quota.primaryWindow?.id, "codex-spend")
        XCTAssertEqual(quota.primaryWindow?.label, "Spend Limit (7265/16000)")
        XCTAssertEqual(quota.primaryWindow?.percentage, 45)
        XCTAssertEqual(quota.primaryWindow?.humanCountdown, "1d 0h")
        // 100 * 0.45 + 5 = 50.0
        XCTAssertEqual(quota.overallScore, 50.0, accuracy: 0.01)
    }

    func testCodexProviderSaveSwitchAndRefreshTokenRotationPersistence() async throws {
        let tempDir = try TestFixtures.tempDirectory(prefix: "codex-provider")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let authFileURL = tempDir.appendingPathComponent("auth.json")

        let expiredAccess = TestFixtures.makeJWT(claims: [
            "exp": Int(Date().addingTimeInterval(-300).timeIntervalSince1970)
        ])
        let freshAccess = TestFixtures.makeJWT(claims: [
            "exp": Int(Date().addingTimeInterval(7200).timeIntervalSince1970)
        ])
        let idToken = TestFixtures.makeJWT(claims: [
            "email": "codex1@example.com",
            "https://api.openai.com/auth": [
                "chatgpt_plan_type": "pro",
                "chatgpt_account_id": "acct_codex_1"
            ]
        ])

        let initialPayload = CodexAuthPayload(
            auth_mode: "chatgpt",
            OPENAI_API_KEY: nil,
            tokens: CodexTokens(
                id_token: idToken,
                access_token: expiredAccess,
                refresh_token: "rt_old_1",
                account_id: "acct_codex_1"
            ),
            last_refresh: "2026-12-09T00:00:00.000Z"
        )
        try AtomicFileWriter.writeAtomic(try initialPayload.encodeAuthJSON(), to: authFileURL, permissions: 0o600)

        let transport = MockHTTPTransport { request in
            let urlStr = request.url?.absoluteString ?? ""
            if urlStr.contains("/oauth/token") {
                let body = """
                {
                  "access_token": "\(freshAccess)",
                  "refresh_token": "rt_rotated_2",
                  "token_type": "Bearer",
                  "expires_in": 7200
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(body.utf8))
            }
            if urlStr.contains("/wham/usage") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(freshAccess)")
                XCTAssertEqual(request.value(forHTTPHeaderField: "ChatGPT-Account-Id"), "acct_codex_1")
                let usageJSON = """
                {
                  "email": "codex1@example.com",
                  "plan_type": "pro",
                  "rate_limit": {
                    "allowed": true,
                    "limit_reached": false,
                    "primary_window": { "used_percent": 10, "limit_window_seconds": 18000, "reset_after_seconds": 3600 },
                    "secondary_window": { "used_percent": 20, "limit_window_seconds": 604800, "reset_after_seconds": 86400 }
                  }
                }
                """
                return HTTPResponse(statusCode: 200, body: Data(usageJSON.utf8))
            }
            return HTTPResponse(statusCode: 404, body: Data())
        }

        let profilesDir = tempDir.appendingPathComponent("profiles")
        let profileStore = FileProfileStore(baseDirectoryURL: profilesDir)
        let oauth = CodexOAuthService(transport: transport)
        let usageClient = CodexUsageClient(transport: transport, oauthService: oauth)
        let provider = CodexProvider(
            profileStore: profileStore,
            authFileURL: authFileURL,
            transport: transport,
            oauthService: oauth,
            usageClient: usageClient
        )

        let saved = try await provider.saveActiveProfile(alias: "codex1", force: false)
        XCTAssertEqual(saved.email, "codex1@example.com")
        XCTAssertEqual(saved.planLabel, "Pro")

        // Fetching quota triggers refresh and MUST persist rotated refresh_token to profile folder & auth.json
        let enriched = try await provider.listProfilesWithQuota()
        XCTAssertEqual(enriched.count, 1)
        XCTAssertEqual(enriched[0].quota?.primaryWindow?.percentage, 90)
        XCTAssertEqual(enriched[0].quota?.secondaryWindow?.percentage, 80)

        let storedFileURL = profilesDir.appendingPathComponent("codex").appendingPathComponent("codex1.json")
        let storedAttrs = try FileManager.default.attributesOfItem(atPath: storedFileURL.path)
        XCTAssertEqual((storedAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let storedPayload = try XCTUnwrap(try profileStore.load(CodexAuthPayload.self, provider: .codex, alias: "codex1"))
        XCTAssertEqual(storedPayload.tokens?.refresh_token, "rt_rotated_2")
        XCTAssertEqual(storedPayload.tokens?.access_token, freshAccess)

        let activeDiskData = try Data(contentsOf: authFileURL)
        let activeDiskPayload = try JSONDecoder().decode(CodexAuthPayload.self, from: activeDiskData)
        XCTAssertEqual(activeDiskPayload.tokens?.refresh_token, "rt_rotated_2")

        // Also test saving an API key profile and switching to it
        let apiProfile = try await provider.addAccount(alias: "api1", method: .apiKey("sk-test-123456789"), force: false)
        XCTAssertEqual(apiProfile.planLabel, "API Key")

        _ = try await provider.switchProfile(alias: "api1")
        let switchedData = try Data(contentsOf: authFileURL)
        let switchedPayload = try JSONDecoder().decode(CodexAuthPayload.self, from: switchedData)
        XCTAssertEqual(switchedPayload.OPENAI_API_KEY, "sk-test-123456789")
        XCTAssertEqual(switchedPayload.auth_mode, "apikey")

        let attrs = try FileManager.default.attributesOfItem(atPath: authFileURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testCodexRemoteSignInRelaysLoginLinkAndCallback() async throws {
        let idToken = TestFixtures.makeJWT(claims: [
            "email": "relay@openai.com",
            "https://api.openai.com/auth": [
                "chatgpt_plan_type": "pro",
                "chatgpt_account_id": "acct_relay"
            ]
        ])
        let transport = MockHTTPTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "https://auth.openai.com/oauth/token")
            return HTTPResponse(statusCode: 200, body: TestRequestHelpers.jsonBody([
                "access_token": "relay-access",
                "refresh_token": "relay-refresh",
                "id_token": idToken,
                "expires_in": 3600,
            ]))
        }
        let browser = MockBrowserOpener()
        // Port 0 keeps the test off the real codex login port 1455.
        let service = CodexOAuthService(transport: transport, browserOpener: browser, config: CodexOAuthConfig(callbackPort: 0))

        let (pending, state, authTask) = try await startRemoteSignIn(browser: browser) { report in
            try await service.authenticateViaBrowser(options: .remote, onPendingSignIn: report)
        }
        XCTAssertTrue(pending.redirectURI.hasSuffix("/auth/callback"))

        XCTAssertThrowsError(try pending.submit(callbackURL: "\(pending.redirectURI)?code=x&state=wrong"))
        try pending.submit(callbackURL: "\(pending.redirectURI)?code=relayed-code&state=\(state)")

        let payload = try await authTask.value
        XCTAssertEqual(payload.tokens?.refresh_token, "relay-refresh")
        XCTAssertEqual(payload.tokens?.account_id, "acct_relay")
        XCTAssertEqual(payload.decodedIdentity.email, "relay@openai.com")

        let form = TestRequestHelpers.formFields(ofBody: transport.recordedRequests[0].httpBody)
        XCTAssertEqual(form["code"], "relayed-code")
        XCTAssertEqual(form["redirect_uri"], pending.redirectURI)
        XCTAssertEqual(
            TestRequestHelpers.codeChallenge(forVerifier: form["code_verifier"] ?? ""),
            TestRequestHelpers.query(of: pending.authorizationURL)["code_challenge"]
        )
    }
}
