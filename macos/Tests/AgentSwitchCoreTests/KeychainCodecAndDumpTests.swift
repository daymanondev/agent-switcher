import XCTest
@testable import AgentSwitchCore

final class KeychainCodecAndDumpTests: XCTestCase {
    func testGoKeyringBase64RoundTrip() throws {
        let payload = AntigravityPayload(
            token: OAuthToken(
                access_token: "ya29.test-access",
                token_type: "Bearer",
                refresh_token: "1//test-refresh",
                expiry: "2026-12-10T12:00:00.000Z",
                expires_in: 3600
            ),
            auth_method: "oauth",
            id_token_email: "alice@example.com"
        )

        let encoded = try KeyringCodec.encode(payload)
        XCTAssertTrue(encoded.hasPrefix(KEYRING_PREFIX))

        let decoded = try KeyringCodec.decode(encoded, as: AntigravityPayload.self)
        XCTAssertEqual(decoded, payload)
    }

    func testDecodePlainJSONFallback() throws {
        let rawJSON = """
        {"token":{"access_token":"abc","token_type":"Bearer","refresh_token":"def"},"id_token_email":"bob@example.com"}
        """
        let decoded = try KeyringCodec.decode(rawJSON, as: AntigravityPayload.self)
        XCTAssertEqual(decoded.token.access_token, "abc")
        XCTAssertEqual(decoded.id_token_email, "bob@example.com")
    }

    func testParseDumpKeychainAccountsQuotedAndHex() {
        // Hex for "antigravity-profile:work-1" -> 616e7469677261766974792d70726f66696c653a776f726b2d31
        let dumpOutput = """
        keychain: "/Users/test/Library/Keychains/login.keychain-db"
        class: "genp"
        attributes:
            0x00000007 <blob>="gemini"
            0x00000008 <blob>="antigravity"
        class: "genp"
        attributes:
            "svce"<blob>="gemini"
            "acct"<blob>="antigravity-profile:pro1"
        class: "genp"
        attributes:
            "svce"<blob>=0x67656d696e69
            "acct"<blob>=0x616e7469677261766974792d70726f66696c653a776f726b2d31
        class: "genp"
        attributes:
            "svce"<blob>="gemini"
            "acct"<blob>="antigravity-profile:pro1"
        class: "genp"
        attributes:
            "svce"<blob>="other-service"
            "acct"<blob>="antigravity-profile:ignored"
        class: "inet"
        attributes:
            "svce"<blob>="gemini"
            "acct"<blob>="antigravity-profile:wrong-class"
        """

        let accounts = parseDumpKeychainAccounts(
            dumpOutput,
            targetService: "gemini",
            prefix: "antigravity-profile:"
        )
        XCTAssertEqual(accounts, ["antigravity-profile:pro1", "antigravity-profile:work-1"])
    }

    func testAliasValidator() throws {
        XCTAssertEqual(try AliasValidator.validate("  work_1-test "), "work_1-test")
        XCTAssertThrowsError(try AliasValidator.validate("   "))
        XCTAssertThrowsError(try AliasValidator.validate("bad alias"))
        XCTAssertThrowsError(try AliasValidator.validate("bad/alias"))
    }
}
