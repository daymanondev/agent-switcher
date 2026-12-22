import XCTest
@testable import AgentSwitchCore

final class AntigravityCoreTests: XCTestCase {
    func testCountdownFormattingParity() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(QuotaMath.formatCountdown(resetDate: nil, now: now), "ready")
        XCTAssertEqual(QuotaMath.formatCountdown(resetDate: now.addingTimeInterval(-10), now: now), "ready")
        XCTAssertEqual(QuotaMath.formatCountdown(resetDate: now.addingTimeInterval(61), now: now), "2m")
        XCTAssertEqual(QuotaMath.formatCountdown(resetDate: now.addingTimeInterval(3 * 3600 + 20 * 60), now: now), "3h 20m")
        XCTAssertEqual(QuotaMath.formatCountdown(resetDate: now.addingTimeInterval(6 * 86400 + 5 * 3600), now: now), "6d 5h")
    }

    func testQuotaNormalizationAndCompositeScoringParity() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let load = LoadCodeAssistResponse(
            cloudaicompanionProject: "proj-123",
            currentTier: CloudCodeTierInfo(id: "g1-pro-tier", name: "Google AI Pro", description: nil, isDefault: true),
            paidTier: CloudCodeTierInfo(id: "g1-pro-tier", name: "Google AI Pro", description: nil, isDefault: true)
        )
        let summary = RetrieveUserQuotaSummaryResponse(
            groups: [
                RawQuotaSummaryGroup(
                    displayName: "3P",
                    description: nil,
                    buckets: [
                        RawQuotaSummaryBucket(bucketId: "3p-5h", displayName: "5h", description: nil, window: "5h", remainingFraction: 0.80, remainingAmount: nil, disabled: false, resetTime: nil),
                        RawQuotaSummaryBucket(bucketId: "3p-weekly", displayName: "Weekly", description: nil, window: "weekly", remainingFraction: 0.50, remainingAmount: nil, disabled: false, resetTime: nil),
                    ]
                )
            ]
        )
        let userQuota = RetrieveUserQuotaResponse(
            buckets: [
                RawUserQuotaBucket(modelId: "gemini-2.5-pro", tokenType: nil, remainingFraction: 1.0, remainingAmount: nil, resetTime: nil),
                RawUserQuotaBucket(modelId: "gemini-2.5-flash", tokenType: nil, remainingFraction: 0.50, remainingAmount: nil, resetTime: nil),
            ]
        )

        let normalized = AntigravityQuotaNormalizer.normalize(
            loadCodeAssist: load,
            quotaSummary: summary,
            userQuota: userQuota,
            now: now
        )

        // Gemini only: avg = (1.0 + 0.50) / 2 = 0.75 -> 100*0.75 + 5 = 80.0
        XCTAssertTrue(normalized.isPaidTier)
        XCTAssertTrue(normalized.isUsable)
        XCTAssertEqual(normalized.primaryWindow?.label, "Gemini")
        XCTAssertEqual(normalized.primaryWindow?.percentage, 75)
        XCTAssertNil(normalized.secondaryWindow)
        XCTAssertTrue(normalized.extraWindows.isEmpty)
        XCTAssertEqual(normalized.overallScore, 80.0, accuracy: 0.001)

        // Test <5% hard bottleneck gate on Gemini fallback
        let depletedGemini = RetrieveUserQuotaResponse(
            buckets: [
                RawUserQuotaBucket(modelId: "gemini-2.5-pro", tokenType: nil, remainingFraction: 0.04, remainingAmount: nil, resetTime: nil),
            ]
        )
        let depleted = AntigravityQuotaNormalizer.normalize(
            loadCodeAssist: load,
            quotaSummary: summary,
            userQuota: depletedGemini,
            now: now
        )
        // (100*0.04 + 5) * 0.10 = 0.90
        XCTAssertEqual(depleted.overallScore, 0.90, accuracy: 0.001)
    }

    func testScorerTieBreakingOrder() {
        let now = Date()
        let qA = AccountQuota(
            tierId: "g1-pro-tier",
            tierDisplayName: "Pro",
            isPaidTier: true,
            isUsable: true,
            primaryWindow: QuotaWindow(id: "5h", label: "5h", remainingFraction: 0.80, percentage: 80, resetTime: now.addingTimeInterval(7200), humanCountdown: "2h 0m"),
            overallScore: 80.0
        )
        let qB = AccountQuota(
            tierId: "g1-pro-tier",
            tierDisplayName: "Pro",
            isPaidTier: true,
            isUsable: true,
            primaryWindow: QuotaWindow(id: "5h", label: "5h", remainingFraction: 0.79, percentage: 79, resetTime: now.addingTimeInterval(1800), humanCountdown: "30m"),
            overallScore: 79.0
        )

        let pA = AccountProfileSummary(provider: .antigravity, alias: "alpha", isActive: false, quota: qA)
        let pB = AccountProfileSummary(provider: .antigravity, alias: "beta", isActive: false, quota: qB)

        // |80 - 79| <= 2.0 -> earlier bottleneck reset wins -> beta
        let best = ProfileScorer.findBest(in: [pA, pB])
        XCTAssertEqual(best?.alias, "beta")
    }

    func testAntigravityProviderSaveUseListAndFallbackPermissions() async throws {
        let tempDir = try TestFixtures.tempDirectory(prefix: "agy-provider")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let profilesDir = tempDir.appendingPathComponent("profiles")
        let profileStore = FileProfileStore(baseDirectoryURL: profilesDir)
        let fallbackURL = tempDir.appendingPathComponent("jetski-standalone-oauth-token")
        let cliTokenURL = tempDir.appendingPathComponent("antigravity-cli").appendingPathComponent("antigravity-oauth-token")

        let keychain = InMemoryKeychainService()
        let activePayload = AntigravityPayload(
            token: OAuthToken(
                access_token: "ya29.active",
                token_type: "Bearer",
                refresh_token: "1//refresh-1",
                expiry: QuotaMath.formatISO8601Date(Date().addingTimeInterval(3600))
            ),
            auth_method: "oauth",
            id_token_email: "one@example.com"
        )
        try await keychain.addGenericPassword(
            service: AntigravityProvider.keychainService,
            account: AntigravityProvider.primaryAccount,
            secret: try KeyringCodec.encode(activePayload)
        )

        let provider = AntigravityProvider(
            keychain: keychain,
            profileStore: profileStore,
            fallbackFileURL: fallbackURL,
            cliTokenFileURL: cliTokenURL,
            transport: MockHTTPTransport { _ in HTTPResponse(statusCode: 200, body: Data()) },
            usageRunner: MockAgyUsageRunner(result: nil)
        )

        let saved = try await provider.saveActiveProfile(alias: "work1", force: false)
        XCTAssertEqual(saved.alias, "work1")
        XCTAssertEqual(saved.email, "one@example.com")

        let savedFileURL = profilesDir.appendingPathComponent("antigravity").appendingPathComponent("work1.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedFileURL.path))
        let savedFileAttrs = try FileManager.default.attributesOfItem(atPath: savedFileURL.path)
        XCTAssertEqual((savedFileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Overwrite primary with a second account and save as work2
        let secondPayload = AntigravityPayload(
            token: OAuthToken(
                access_token: "ya29.second",
                token_type: "Bearer",
                refresh_token: "1//refresh-2",
                expiry: QuotaMath.formatISO8601Date(Date().addingTimeInterval(3600))
            ),
            auth_method: "oauth",
            id_token_email: "two@example.com"
        )
        try await keychain.addGenericPassword(
            service: AntigravityProvider.keychainService,
            account: AntigravityProvider.primaryAccount,
            secret: try KeyringCodec.encode(secondPayload)
        )
        _ = try await provider.saveActiveProfile(alias: "work2", force: false)

        // Switch back to work1
        let switched = try await provider.switchProfile(alias: "work1")
        XCTAssertEqual(switched.alias, "work1")
        XCTAssertEqual(switched.previousAlias, "work2")

        // Verify fallback file contents & 0600 permissions
        let fallbackData = try Data(contentsOf: fallbackURL)
        let decodedFallback = try JSONDecoder().decode(AntigravityPayload.self, from: fallbackData)
        XCTAssertEqual(decodedFallback.id_token_email, "one@example.com")
        XCTAssertEqual(decodedFallback.auth_method, "consumer")

        let attrs = try FileManager.default.attributesOfItem(atPath: fallbackURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let cliData = try Data(contentsOf: cliTokenURL)
        let decodedCLI = try JSONDecoder().decode(AntigravityPayload.self, from: cliData)
        XCTAssertEqual(decodedCLI.id_token_email, "one@example.com")
        XCTAssertEqual(decodedCLI.auth_method, "consumer")
        let cliAttrs = try FileManager.default.attributesOfItem(atPath: cliTokenURL.path)
        XCTAssertEqual((cliAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let profiles = try await provider.listProfiles()
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(profiles.first(where: { $0.isActive })?.alias, "work1")
    }

    func testCloudCodeClientSendsAntigravityUserAgentHeader() async throws {
        let transport = MockHTTPTransport { request in
            XCTAssertTrue((request.value(forHTTPHeaderField: "User-Agent") ?? "").hasPrefix("antigravity/"))
            let json = #"{"cloudaicompanionProject":"proj-1"}"#
            return HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }
        let token = OAuthToken(
            access_token: "ya29.valid",
            token_type: "Bearer",
            refresh_token: "1//refresh",
            expiry: QuotaMath.formatISO8601Date(Date().addingTimeInterval(3600))
        )
        let client = CloudCodeClient(token: token, transport: transport)
        let resp = try await client.loadCodeAssist()
        XCTAssertEqual(resp.cloudaicompanionProject, "proj-1")
    }

    func testDisabled5hWindowAndGeminiBucketFiltering() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let load = LoadCodeAssistResponse(
            cloudaicompanionProject: "proj-ultra",
            currentTier: CloudCodeTierInfo(id: "free-tier", name: "Antigravity", description: nil, isDefault: true),
            paidTier: CloudCodeTierInfo(id: "g1-ultra-tier", name: "Google AI Ultra", description: nil, isDefault: true)
        )
        let summary = RetrieveUserQuotaSummaryResponse(
            groups: [
                RawQuotaSummaryGroup(
                    displayName: "Claude and GPT models",
                    description: nil,
                    buckets: [
                        RawQuotaSummaryBucket(bucketId: "3p-weekly", displayName: "Weekly", description: nil, window: "weekly", remainingFraction: 0.0, remainingAmount: nil, disabled: false, resetTime: nil),
                        RawQuotaSummaryBucket(bucketId: "3p-5h", displayName: "5h", description: nil, window: "5h", remainingFraction: 1.0, remainingAmount: nil, disabled: true, resetTime: nil),
                    ]
                )
            ]
        )
        let userQuota = RetrieveUserQuotaResponse(
            buckets: [
                RawUserQuotaBucket(modelId: "claude-opus-5-5-high", tokenType: nil, remainingFraction: 1.0, remainingAmount: nil, resetTime: nil),
                RawUserQuotaBucket(modelId: "gemini-2.5-flash", tokenType: nil, remainingFraction: 0.80, remainingAmount: nil, resetTime: nil),
                RawUserQuotaBucket(modelId: "gemini-3-flash", tokenType: nil, remainingFraction: 0.60, remainingAmount: nil, resetTime: nil),
            ]
        )

        let normalized = AntigravityQuotaNormalizer.normalize(
            loadCodeAssist: load,
            quotaSummary: summary,
            userQuota: userQuota,
            now: now
        )

        XCTAssertTrue(normalized.isPaidTier)
        XCTAssertEqual(normalized.tierDisplayName, "Google AI Ultra")
        // Gemini average only counts gemini-* buckets -> (0.80 + 0.60) / 2 = 0.70 (70%)
        XCTAssertEqual(normalized.primaryWindow?.label, "Gemini")
        XCTAssertEqual(normalized.primaryWindow?.percentage, 70)
        XCTAssertNil(normalized.secondaryWindow)
        XCTAssertTrue(normalized.extraWindows.isEmpty)
        // 100*0.70 + 5 = 75.0
        XCTAssertEqual(normalized.overallScore, 75.0, accuracy: 0.001)
    }

    func testNormalizeFromCLIUsageIncludesGemini5hAndGeminiWeekly() {
        let now = Date(timeIntervalSince1970: 1_797_050_000)
        let load = LoadCodeAssistResponse(
            cloudaicompanionProject: "proj-ultra",
            currentTier: CloudCodeTierInfo(id: "free-tier", name: "Antigravity", description: nil, isDefault: true),
            paidTier: CloudCodeTierInfo(id: "g1-ultra-tier", name: "Google AI Ultra", description: nil, isDefault: true)
        )
        let usageData = AgyUsageCommandData(
            description: nil,
            groups: [
                AgyUsageGroup(
                    name: "Gemini Models",
                    description: nil,
                    buckets: [
                        AgyUsageBucket(id: "gemini-weekly", name: "Weekly Limit Remaining", window: "weekly", remaining_fraction: 0.2344, reset_time: QuotaMath.formatISO8601Date(now.addingTimeInterval(3 * 86400)), disabled: false),
                        AgyUsageBucket(id: "gemini-5h", name: "Five Hour Limit Remaining", window: "5h", remaining_fraction: 0.8891, reset_time: QuotaMath.formatISO8601Date(now.addingTimeInterval(660)), disabled: false),
                    ]
                ),
                AgyUsageGroup(
                    name: "Claude and GPT models",
                    description: nil,
                    buckets: [
                        AgyUsageBucket(id: "3p-weekly", name: "Weekly Limit Remaining", window: "weekly", remaining_fraction: 0.0, reset_time: QuotaMath.formatISO8601Date(now.addingTimeInterval(3 * 86400 + 21 * 3600)), disabled: false),
                        AgyUsageBucket(id: "3p-5h", name: "Five Hour Limit Remaining", window: "5h", remaining_fraction: 1.0, reset_time: nil, disabled: true),
                    ]
                ),
            ]
        )

        let quota = AntigravityQuotaNormalizer.normalizeFromCLIUsage(
            usageData: usageData,
            loadCodeAssist: load,
            now: now
        )

        XCTAssertEqual(quota.tierDisplayName, "Google AI Ultra")
        XCTAssertTrue(quota.isPaidTier)
        XCTAssertEqual(quota.primaryWindow?.id, "gemini-5h")
        XCTAssertEqual(quota.primaryWindow?.label, "Gemini (5h)")
        XCTAssertEqual(quota.primaryWindow?.percentage, 89)
        XCTAssertEqual(quota.secondaryWindow?.id, "gemini-weekly")
        XCTAssertEqual(quota.secondaryWindow?.label, "Gemini (Weekly)")
        XCTAssertEqual(quota.secondaryWindow?.percentage, 23)
        XCTAssertTrue(quota.extraWindows.isEmpty)
        // 60*0.8891 + 40*0.2344 + 5 = 53.346 + 9.376 + 5 = 67.72
        XCTAssertEqual(quota.overallScore, 67.72, accuracy: 0.01)
    }

    func testSanitizedEnvironmentStripsLeakedAntigravityVars() {
        let base: [String: String] = [
            "PATH": "/usr/bin:/bin",
            "USER": "testuser",
            "TMPDIR": "/tmp",
            "HTTPS_PROXY": "http://127.0.0.1:51155",
            "HTTP_PROXY": "http://127.0.0.1:51155",
            "https_proxy": "http://127.0.0.1:51155",
            "http_proxy": "http://127.0.0.1:51155",
            "SSL_CERT_FILE": "/tmp/proxy_cert.pem",
            "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH": "/tmp/proxy_cert.pem",
            "HOME": "/Users/original",
            "ANTIGRAVITY_APP_DATA_DIR": "/Users/original/.gemini/antigravity",
            "ANTIGRAVITY_LS_ADDRESS": "localhost:1234",
            "AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP": "1",
            "JETSKI_APP_DATA_DIR": "/tmp/jetski",
            "GEMINI_HOME": "/Users/original/.gemini",
        ]

        let sanitized = LocalAgyCLIUsageRunner.sanitizedEnvironment(
            base: base,
            tempHomePath: "/tmp/agy-usage-123"
        )

        XCTAssertEqual(sanitized["HOME"], "/tmp/agy-usage-123")
        XCTAssertEqual(sanitized["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"], "1")
        XCTAssertEqual(sanitized["PATH"], "/usr/bin:/bin")
        XCTAssertEqual(sanitized["USER"], "testuser")
        XCTAssertEqual(sanitized["TMPDIR"], "/tmp")
        XCTAssertNil(sanitized["HTTPS_PROXY"])
        XCTAssertNil(sanitized["HTTP_PROXY"])
        XCTAssertNil(sanitized["https_proxy"])
        XCTAssertNil(sanitized["http_proxy"])
        XCTAssertNil(sanitized["SSL_CERT_FILE"])
        XCTAssertNil(sanitized["GRPC_DEFAULT_SSL_ROOTS_FILE_PATH"])
        XCTAssertNil(sanitized["ANTIGRAVITY_APP_DATA_DIR"])
        XCTAssertNil(sanitized["ANTIGRAVITY_LS_ADDRESS"])
        XCTAssertNil(sanitized["AGY_REQUIRE_AUTHENTICATED_UI_BOOTSTRAP"])
        XCTAssertNil(sanitized["JETSKI_APP_DATA_DIR"])
        XCTAssertNil(sanitized["GEMINI_HOME"])
    }

    func testAntigravityRemoteSignInRelaysLoginLinkAndCallback() async throws {
        let transport = MockHTTPTransport { request in
            XCTAssertEqual(request.url?.absoluteString, "https://oauth2.googleapis.com/token")
            return HTTPResponse(statusCode: 200, body: TestRequestHelpers.jsonBody([
                "access_token": "ya29.relayed",
                "refresh_token": "1//relay-refresh",
                "expires_in": 3600,
                "token_type": "Bearer",
                "id_token": TestFixtures.makeJWT(claims: ["email": "relay@gmail.com"]),
            ]))
        }
        let browser = MockBrowserOpener()
        let service = AntigravityOAuthService(
            transport: transport,
            browserOpener: browser,
            config: AntigravityOAuthConfig(
                clientId: "1071006060591-relaytest.apps.googleusercontent.com",
                clientSecret: "GOCSPX-relaytestsecret000000000000000"
            )
        )

        let (pending, state, authTask) = try await startRemoteSignIn(browser: browser) { report in
            try await service.authenticateViaBrowser(options: .remote, onPendingSignIn: report)
        }

        // A wrong paste keeps the sign-in alive; the relayed callback finishes it.
        XCTAssertThrowsError(try pending.submit(callbackURL: "\(pending.redirectURI)?code=x&state=wrong"))
        try pending.submit(callbackURL: "\(pending.redirectURI)?code=relayed-code&state=\(state)")
        XCTAssertTrue(pending.isAnswered)

        let payload = try await authTask.value
        XCTAssertEqual(payload.token.refresh_token, "1//relay-refresh")
        XCTAssertEqual(payload.id_token_email, "relay@gmail.com")

        // The exchanged code is bound to the PKCE verifier behind the link's challenge.
        let form = TestRequestHelpers.formFields(ofBody: transport.recordedRequests[0].httpBody)
        XCTAssertEqual(form["code"], "relayed-code")
        XCTAssertEqual(form["redirect_uri"], pending.redirectURI)
        XCTAssertEqual(
            TestRequestHelpers.codeChallenge(forVerifier: form["code_verifier"] ?? ""),
            TestRequestHelpers.query(of: pending.authorizationURL)["code_challenge"]
        )
    }
}
