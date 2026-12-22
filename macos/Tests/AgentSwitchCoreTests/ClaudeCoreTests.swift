import XCTest
@testable import AgentSwitchCore

final class ClaudeCoreTests: XCTestCase {
    func testClaudeQuotaNormalizationAndScoring() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let usage = ClaudeUsageResponse(
            five_hour: ClaudeUsageWindowRaw(
                utilization: 20,
                resets_at: "2023-11-15T00:13:20Z"
            ),
            seven_day: ClaudeUsageWindowRaw(
                utilization: 50,
                resets_at: "2023-11-17T22:13:20Z"
            ),
            seven_day_sonnet: ClaudeUsageWindowRaw(
                utilization: 10,
                resets_at: "2023-11-17T22:13:20Z"
            )
        )
        let payload = ClaudeProfilePayload(
            claudeAiOauth: ClaudeOAuthData(
                accessToken: "sk-ant-oat01-test",
                subscriptionType: "max",
                rateLimitTier: "default_claude_max_20x"
            ),
            email: "dev@example.com"
        )

        let quota = ClaudeQuotaNormalizer.normalize(usage: usage, payload: payload, now: now)
        XCTAssertEqual(quota.tierDisplayName, "Claude Max 20x")
        XCTAssertTrue(quota.isUsable)
        XCTAssertEqual(quota.primaryWindow?.percentage, 80)
        XCTAssertEqual(quota.secondaryWindow?.percentage, 50)
        XCTAssertEqual(quota.extraWindows.count, 1)
        XCTAssertEqual(quota.overallScore, 68.0, accuracy: 0.01) // 0.6*80 + 0.4*50 = 68
    }

    func testClaudeProviderPreservesMCPOAuthAndRefreshes401() async throws {
        let keychain = InMemoryKeychainService()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let profilesDir = tempDir.appendingPathComponent("profiles")
        let profileStore = FileProfileStore(baseDirectoryURL: profilesDir)

        let claudeJSON = tempDir.appendingPathComponent(".claude.json")
        try """
        {
          "oauthAccount": {
            "accountUuid": "acct-123",
            "emailAddress": "alice@example.com",
            "organizationUuid": "org-456",
            "displayName": "Alice"
          }
        }
        """.write(to: claudeJSON, atomically: true, encoding: .utf8)

        let futureMs = Int64((Date().timeIntervalSince1970 + 3600) * 1000)
        let activeSecret = """
        {
          "claudeAiOauth": {
            "accessToken": "old-access-alice",
            "refreshToken": "rt-alice-1",
            "expiresAt": \(futureMs),
            "subscriptionType": "max",
            "rateLimitTier": "default_claude_max_5x"
          },
          "mcpOAuth": {
            "linear": { "token": "keep-this-mcp-token" }
          }
        }
        """
        try await keychain.addGenericPassword(
            service: ClaudeProvider.activeKeychainService,
            account: "tester",
            secret: activeSecret,
            updateExisting: true
        )

        let bobPayload = ClaudeProfilePayload(
            claudeAiOauth: ClaudeOAuthData(
                accessToken: "bob-stale-access",
                refreshToken: "rt-bob-1",
                expiresAt: futureMs,
                subscriptionType: "pro"
            ),
            email: "bob@example.com",
            accountUuid: "acct-bob"
        )
        try profileStore.save(bobPayload, provider: .claude, alias: "bob")

        let transport = MockHTTPTransport { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/v1/oauth/token") {
                let body = """
                {
                  "access_token": "bob-fresh-access",
                  "refresh_token": "rt-bob-rotated",
                  "expires_in": 3600
                }
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            if url.contains("/api/oauth/usage") {
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                if auth.contains("bob-stale-access") {
                    return HTTPResponse(statusCode: 401, headers: [:], body: Data("unauthorized".utf8))
                }
                if auth.contains("bob-fresh-access") {
                    let usage = """
                    {
                      "five_hour": { "utilization": 10, "resets_at": "2026-12-11T00:00:00Z" },
                      "seven_day": { "utilization": 20, "resets_at": "2026-12-16T00:00:00Z" }
                    }
                    """
                    return HTTPResponse(statusCode: 200, headers: [:], body: Data(usage.utf8))
                }
                let usage = """
                {
                  "five_hour": { "utilization": 85, "resets_at": "2026-12-11T00:00:00Z" },
                  "seven_day": { "utilization": 90, "resets_at": "2026-12-16T00:00:00Z" }
                }
                """
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(usage.utf8))
            }
            XCTFail("Unexpected request URL: \(url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }

        let provider = ClaudeProvider(
            keychain: keychain,
            profileStore: profileStore,
            activeAccountName: "tester",
            claudeJSONURL: claudeJSON,
            transport: transport
        )

        let savedAlice = try await provider.saveActiveProfile(alias: "alice", force: false)
        XCTAssertEqual(savedAlice.email, "alice@example.com")
        XCTAssertTrue(savedAlice.isActive)

        let withQuota = try await provider.listProfilesWithQuota()
        XCTAssertEqual(withQuota.count, 2)

        let best = try await provider.switchToBest()
        XCTAssertEqual(best.alias, "bob")

        // Verify mcpOAuth was preserved in active Claude Code Keychain slot after switching to bob
        let updatedActiveRaw = try await keychain.findGenericPassword(
            service: ClaudeProvider.activeKeychainService,
            account: "tester"
        )
        let activeData = try XCTUnwrap(updatedActiveRaw?.data(using: .utf8))
        let rootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: activeData) as? [String: Any])
        let mcpOAuth = rootObj["mcpOAuth"] as? [String: Any]
        XCTAssertNotNil(mcpOAuth?["linear"])

        // Verify rotated refresh token was persisted on bob's stored profile file
        let bobURL = profilesDir.appendingPathComponent("claude").appendingPathComponent("bob.json")
        let bobAttrs = try FileManager.default.attributesOfItem(atPath: bobURL.path)
        XCTAssertEqual((bobAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let storedBob = try XCTUnwrap(try profileStore.load(ClaudeProfilePayload.self, provider: .claude, alias: "bob"))
        XCTAssertEqual(storedBob.claudeAiOauth.refreshToken, "rt-bob-rotated")
    }

    func testClaudeRemoteSignInRelaysLoginLinkAndCallback() async throws {
        let transport = MockHTTPTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "https://console.anthropic.com/v1/oauth/token")
            return HTTPResponse(statusCode: 200, body: TestRequestHelpers.jsonBody([
                "access_token": "relay-access",
                "refresh_token": "relay-refresh",
                "expires_in": 3600,
                "scope": "user:profile user:inference user:sessions:claude_code",
                "account": ["uuid": "acc_relay", "email_address": "relay@anthropic.com"],
                "organization": ["uuid": "org_relay"],
            ]))
        }
        let browser = MockBrowserOpener()
        let service = ClaudeOAuthService(transport: transport, browserOpener: browser, config: ClaudeOAuthConfig(callbackPort: 0))

        let (pending, state, authTask) = try await startRemoteSignIn(browser: browser) { report in
            try await service.authenticateViaBrowser(options: .remote, onPendingSignIn: report)
        }
        XCTAssertTrue(pending.redirectURI.hasSuffix("/callback"))

        XCTAssertThrowsError(try pending.submit(callbackURL: "\(pending.redirectURI)?code=x&state=wrong"))
        try pending.submit(callbackURL: "\(pending.redirectURI)?code=relayed-code&state=\(state)")

        let payload = try await authTask.value
        XCTAssertEqual(payload.claudeAiOauth.refreshToken, "relay-refresh")
        XCTAssertEqual(payload.email, "relay@anthropic.com")
        XCTAssertEqual(payload.accountUuid, "acc_relay")
        XCTAssertEqual(payload.organizationUuid, "org_relay")

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.recordedRequests[0].httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body["code"], "relayed-code")
        XCTAssertEqual(body["redirect_uri"], pending.redirectURI)
        XCTAssertEqual(
            TestRequestHelpers.codeChallenge(forVerifier: body["code_verifier"] ?? ""),
            TestRequestHelpers.query(of: pending.authorizationURL)["code_challenge"]
        )
    }
}
