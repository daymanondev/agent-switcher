import XCTest
@testable import AgentSwitchCore

final class CredentialBundleTests: XCTestCase {
    private let antigravityJSON = """
    {
      "auth_method": "consumer",
      "id_token_email": "agy@example.com",
      "token": {
        "access_token": "ya29.agy-access",
        "expires_in": 3599,
        "expiry": "2026-12-30T12:00:00.000Z",
        "refresh_token": "1//agy-refresh",
        "token_type": "Bearer"
      }
    }
    """

    private let codexOAuthJSON = """
    {
      "OPENAI_API_KEY": null,
      "auth_mode": "chatgpt",
      "last_refresh": "2026-12-23T06:00:00.000Z",
      "tokens": {
        "access_token": "eyJ.codex.access",
        "account_id": "acct-123",
        "id_token": "eyJhbGciOiJub25lIn0.eyJlbWFpbCI6ImNvZGV4QGV4YW1wbGUuY29tIiwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9hdXRoIjp7ImNoYXRncHRfcGxhbl90eXBlIjoicHJvIn19.sig",
        "refresh_token": "rt_codex_123"
      }
    }
    """

    private let codexApiKeyJSON = """
    {
      "OPENAI_API_KEY": "sk-test-secret-key",
      "auth_mode": "apikey",
      "last_refresh": null,
      "tokens": null
    }
    """

    private let claudeJSON = """
    {
      "accountUuid": "acct-claude",
      "claudeAiOauth": {
        "accessToken": "sk-ant-oat01-test",
        "expiresAt": 1796889999000,
        "rateLimitTier": "default_claude_max_20x",
        "refreshToken": "sk-ant-ort01-test",
        "scopes": ["user:inference", "user:profile"],
        "subscriptionType": "max"
      },
      "displayName": "Claude User",
      "email": "claude@example.com",
      "organizationUuid": "org-claude"
    }
    """

    private let geminiJSON = """
    {
      "access_token": "ya29.gemini-access",
      "email": "gemini@example.com",
      "expiry_date": 1796889999000,
      "refresh_token": "1//gemini-refresh",
      "scope": "https://www.googleapis.com/auth/cloud-platform",
      "token_type": "Bearer"
    }
    """

    func testCrossPlatformDeterministicVector() throws {
        let passphrase = "cross-platform-secret-42"
        let salt = Data(base64Encoded: "AAECAwQFBgcICQoLDA0ODw==")!
        let derivedKey = try CredentialBundleCodec.derivePBKDF2SHA256Key(
            passphrase: passphrase,
            salt: salt,
            iterations: 10_000,
            keyByteCount: 32
        )
        let keyHex = derivedKey.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(keyHex, "322ceb98daf18245dc65e705f835edd1195b302187e87cf488db761caa7af737")

        let vectorEnvelope = """
        {
          "alias": "vector",
          "cipher": {
            "algorithm": "aes-256-gcm",
            "ciphertext": "vXaiXEvxdibgPJ7xCLBl87CaFP1pEiqfctCoac2d31OwtQosoEvTF5aHyOW54auxB8RSp44BAvkLA3GEZvPIAHoTjTImGHoF860zCEXKL4EZaliY+R79bHbk+OEx3f8S/p8m8Kn5KfHYT0h/bwjeF3qyJfqaptDDd1GOgm4W2NeZNNiKN43KyXnP8sMdjMYyxZ1tQo6K94eSCvSnQutbRegOPdkYNqQe",
            "nonce": "EBESExQVFhcYGRob",
            "tag": "QB5s7GLXPG5Tjn5cWNmb6w=="
          },
          "encrypted": true,
          "exportedAt": "2026-12-23T07:00:00.000Z",
          "format": "agent-switch-credential",
          "kdf": {
            "algorithm": "pbkdf2-sha256",
            "iterations": 10000,
            "salt": "AAECAwQFBgcICQoLDA0ODw=="
          },
          "provider": "antigravity",
          "version": 1
        }
        """

        let decoded = try CredentialBundleCodec.decode(text: vectorEnvelope, passphrase: passphrase)
        XCTAssertEqual(decoded.provider, .antigravity)
        XCTAssertEqual(decoded.suggestedAlias, "vector")
        XCTAssertEqual(decoded.email, "vector@example.com")

        let payload = try JSONDecoder().decode(AntigravityPayload.self, from: decoded.rawProfileJSON)
        XCTAssertEqual(payload.token.access_token, "ya29.vector-access")
        XCTAssertEqual(payload.token.refresh_token, "1//vector-refresh")

        // Tampering with provider must fail GCM AAD authentication
        let tampered = vectorEnvelope.replacingOccurrences(of: "\"antigravity\"", with: "\"gemini\"")
        XCTAssertThrowsError(try CredentialBundleCodec.decode(text: tampered, passphrase: passphrase)) { error in
            XCTAssertEqual(error as? AgentSwitchError, .invalidPassphrase)
        }
    }

    func testRoundTripAllProvidersEncryptedAndPlain() throws {
        let cases: [(ProviderID, String, String, String?)] = [
            (.antigravity, "agy1", antigravityJSON, "agy@example.com"),
            (.codex, "cdx1", codexOAuthJSON, "codex@example.com"),
            (.codex, "cdxkey", codexApiKeyJSON, nil),
            (.claude, "cld1", claudeJSON, "claude@example.com"),
            (.gemini, "gem1", geminiJSON, "gemini@example.com"),
        ]

        for (provider, alias, json, expectedEmail) in cases {
            // Encrypted round-trip via wrapped agyswitch1: text
            let encrypted = try CredentialBundleCodec.encode(
                provider: provider,
                alias: alias,
                profileJSON: Data(json.utf8),
                passphrase: "my-strong-passphrase",
                iterations: 10_000
            )
            XCTAssertTrue(encrypted.isEncrypted)
            XCTAssertTrue(encrypted.shareableText.hasPrefix("agyswitch1:"))
            XCTAssertEqual(encrypted.suggestedFilename, "\(provider.rawValue)-\(alias).agyswitch.json")

            // Wrap shareable text with line breaks like chat apps do
            let wrapped = stride(from: 0, to: encrypted.shareableText.count, by: 40).map { offset -> String in
                let start = encrypted.shareableText.index(encrypted.shareableText.startIndex, offsetBy: offset)
                let end = encrypted.shareableText.index(start, offsetBy: 40, limitedBy: encrypted.shareableText.endIndex) ?? encrypted.shareableText.endIndex
                return String(encrypted.shareableText[start..<end])
            }.joined(separator: "\n  ")

            let header = try CredentialBundleCodec.inspect(text: "  \(wrapped)\n")
            XCTAssertEqual(header.provider, provider)
            XCTAssertEqual(header.alias, alias)
            XCTAssertTrue(header.isEncrypted)
            XCTAssertFalse(header.isRawProfileFallback)

            let decodedEnc = try CredentialBundleCodec.decode(text: wrapped, passphrase: "my-strong-passphrase")
            XCTAssertEqual(decodedEnc.provider, provider)
            XCTAssertEqual(decodedEnc.suggestedAlias, alias)
            XCTAssertEqual(decodedEnc.email, expectedEmail)

            // Plaintext round-trip via JSON
            let plain = try CredentialBundleCodec.encode(
                provider: provider,
                alias: alias,
                profileJSON: Data(json.utf8),
                passphrase: nil
            )
            XCTAssertFalse(plain.isEncrypted)
            let decodedPlain = try CredentialBundleCodec.decode(plain.jsonData, passphrase: nil)
            XCTAssertEqual(decodedPlain.provider, provider)
            XCTAssertEqual(decodedPlain.email, expectedEmail)

            // Verify Codex explicit nulls survive canonicalization
            if provider == .codex {
                let text = String(data: decodedPlain.rawProfileJSON, encoding: .utf8) ?? ""
                if alias == "cdx1" {
                    XCTAssertTrue(text.contains("\"OPENAI_API_KEY\" : null"))
                } else {
                    XCTAssertTrue(text.contains("\"tokens\" : null"))
                }
            }

            // Raw provider JSON fallback
            let rawHeader = try CredentialBundleCodec.inspect(text: json)
            XCTAssertEqual(rawHeader.provider, provider)
            XCTAssertTrue(rawHeader.isRawProfileFallback)
            XCTAssertFalse(rawHeader.isEncrypted)

            let decodedRaw = try CredentialBundleCodec.decode(text: json, passphrase: nil)
            XCTAssertEqual(decodedRaw.provider, provider)
            XCTAssertEqual(decodedRaw.email, expectedEmail)
        }
    }

    func testTransferServiceFilePermissionsAndConflictHandling() throws {
        let tempDir = try TestFixtures.tempDirectory(prefix: "cred-bundle-test")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = FileProfileStore(baseDirectoryURL: tempDir.appendingPathComponent("profiles"))
        try store.writeProfileData(Data(codexOAuthJSON.utf8), provider: .codex, alias: "work")

        let service = CredentialTransferService(profileStore: store)
        let exportURL = tempDir.appendingPathComponent("exported-work.agyswitch.json")

        let exported = try service.exportProfileToFile(
            provider: .codex,
            alias: "work",
            destinationURL: exportURL,
            passphrase: "export-passphrase"
        )
        XCTAssertTrue(exported.isEncrypted)

        let attrs = try FileManager.default.attributesOfItem(atPath: exportURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let data = try Data(contentsOf: exportURL)

        // Missing passphrase
        XCTAssertThrowsError(try service.importCredential(data, passphrase: nil)) { error in
            XCTAssertEqual(error as? AgentSwitchError, .passphraseRequired)
        }

        // Wrong passphrase
        XCTAssertThrowsError(try service.importCredential(data, passphrase: "wrong")) { error in
            XCTAssertEqual(error as? AgentSwitchError, .invalidPassphrase)
        }

        // Duplicate alias without force
        XCTAssertThrowsError(try service.importCredential(data, passphrase: "export-passphrase", force: false)) { error in
            XCTAssertEqual(error as? AgentSwitchError, .profileAlreadyExists("work"))
        }

        // Path traversal alias rejected
        XCTAssertThrowsError(try service.importCredential(data, passphrase: "export-passphrase", aliasOverride: "../escape"))

        // Import with alias override succeeds
        let imported = try service.importCredential(
            data,
            passphrase: "export-passphrase",
            aliasOverride: "work-copy",
            force: false
        )
        XCTAssertEqual(imported.provider, .codex)
        XCTAssertEqual(imported.alias, "work-copy")
        XCTAssertEqual(imported.email, "codex@example.com")
        XCTAssertFalse(imported.overwroteExisting)
        XCTAssertTrue(try store.profileExists(provider: .codex, alias: "work-copy"))

        // Overwrite with force succeeds
        let overwritten = try service.importCredential(
            data,
            passphrase: "export-passphrase",
            aliasOverride: "work",
            force: true
        )
        XCTAssertTrue(overwritten.overwroteExisting)
    }

    func testRejectsTamperedCiphertextAndInvalidIterations() throws {
        let encrypted = try CredentialBundleCodec.encode(
            provider: .claude,
            alias: "main",
            profileJSON: Data(claudeJSON.utf8),
            passphrase: "secret",
            iterations: 10_000
        )

        var json = try JSONSerialization.jsonObject(with: encrypted.jsonData) as! [String: Any]
        var cipher = json["cipher"] as! [String: Any]
        var tagBytes = Data(base64Encoded: cipher["tag"] as! String)!
        tagBytes[0] ^= 0xFF
        cipher["tag"] = tagBytes.base64EncodedString()
        json["cipher"] = cipher
        let tamperedTagData = try JSONSerialization.data(withJSONObject: json)

        XCTAssertThrowsError(try CredentialBundleCodec.decode(tamperedTagData, passphrase: "secret")) { error in
            XCTAssertEqual(error as? AgentSwitchError, .invalidPassphrase)
        }

        var lowIter = try JSONSerialization.jsonObject(with: encrypted.jsonData) as! [String: Any]
        var kdf = lowIter["kdf"] as! [String: Any]
        kdf["iterations"] = 100
        lowIter["kdf"] = kdf
        let lowIterData = try JSONSerialization.data(withJSONObject: lowIter)

        XCTAssertThrowsError(try CredentialBundleCodec.decode(lowIterData, passphrase: "secret"))
    }
}
