import XCTest
import CryptoKit
@testable import AgentSwitchCore

final class OAuthAndLoopbackTests: XCTestCase {
    func testPKCEPairChallengeMatchesSHA256() {
        let pkce = PKCEPair.generate()
        XCTAssertFalse(pkce.codeVerifier.isEmpty)
        XCTAssertFalse(pkce.state.isEmpty)

        let expectedDigest = SHA256.hash(data: Data(pkce.codeVerifier.utf8))
        let expectedChallenge = Data(expectedDigest).base64URLEncodedString()
        XCTAssertEqual(pkce.codeChallenge, expectedChallenge)
    }

    func testExtractOAuthCandidatesFromMockBinary() throws {
        let tempDir = try TestFixtures.tempDirectory(prefix: "agy-bin")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let binaryURL = tempDir.appendingPathComponent("agy")

        let mockIdPrefix = "1071006060591-"
        let mockIdSuffix = "abcdef1234567890abcdef1234.apps.googleusercontent.com"
        let mockClientId = mockIdPrefix + mockIdSuffix

        let mockSecretPrefix = "GOCSPX-"
        let mockSecretSuffix = String(repeating: "a1", count: 14)
        let mockClientSecret = mockSecretPrefix + mockSecretSuffix

        let fakeContent = "some_header_bytes_\(mockClientId)\nmore_bytes_\(mockClientSecret)_footer\n"
        try Data(fakeContent.utf8).write(to: binaryURL)

        let candidates = AntigravityOAuthService.extractOAuthCandidates(fromBinaryAt: binaryURL.path)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].clientId, mockClientId)
        XCTAssertEqual(candidates[0].clientSecret, mockClientSecret)
    }

    func testLoopbackOAuthServerReceivesCallback() async throws {
        let server = try LoopbackOAuthServer(port: 0, callbackPath: "/oauth2callback")
        defer { server.close() }

        let state = "state-xyz-123"
        let waitTask = Task {
            try await server.waitForCallback(expectedState: state, timeoutSeconds: 5)
        }

        // Brief yield so accept loop is listening
        try await Task.sleep(nanoseconds: 50_000_000)

        let callbackURL = URL(string: "\(server.redirectURI)?code=auth_code_999&state=\(state)")!
        let (_, response) = try await URLSession.shared.data(from: callbackURL)
        let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(httpResponse.statusCode, 200)

        let result = try await waitTask.value
        XCTAssertEqual(result.code, "auth_code_999")
        XCTAssertEqual(result.state, state)
    }

    func testSubmitCallbackResolvesPendingWaitFromPastedURL() async throws {
        let server = try LoopbackOAuthServer(port: 0, callbackPath: "/oauth2callback")
        let state = "state-relay-123"
        let waitTask = Task {
            try await server.waitForCallback(expectedState: state, timeoutSeconds: 5)
        }
        while !server.isWaitingForCallback {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        // A remote browser can't reach this Mac, so its callback URL only arrives as pasted text.
        let pasted = "http://127.0.0.1:9/oauth2callback?code=4%2F0Ab-relayed&state=\(state)"
        let result = try server.submitCallback("  \(pasted)\n")
        XCTAssertEqual(result.code, "4/0Ab-relayed")
        XCTAssertEqual(result.state, state)
        XCTAssertTrue(server.isAnswered)
        XCTAssertFalse(server.isWaitingForCallback)

        let resolved = try await waitTask.value
        XCTAssertEqual(resolved.code, "4/0Ab-relayed")
    }

    func testSubmitCallbackRejectsBadURLsAndKeepsWaiting() async throws {
        let server = try LoopbackOAuthServer(port: 0, callbackPath: "/oauth2callback")
        let state = "state-relay-456"
        let waitTask = Task {
            try await server.waitForCallback(expectedState: state, timeoutSeconds: 10)
        }
        while !server.isWaitingForCallback {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let callback = server.redirectURI

        // The login link itself, a foreign path, a missing code, another link's state, a denied
        // consent, and things that aren't URLs at all.
        XCTAssertThrowsError(try server.submitCallback("https://accounts.google.com/o/oauth2/v2/auth?client_id=x&state=\(state)"))
        XCTAssertThrowsError(try server.submitCallback("http://127.0.0.1:9/other?code=a&state=\(state)"))
        XCTAssertThrowsError(try server.submitCallback("\(callback)?state=\(state)"))
        XCTAssertThrowsError(try server.submitCallback("\(callback)?code=a&state=tampered")) { error in
            XCTAssertTrue(error.localizedDescription.contains("state mismatch"), error.localizedDescription)
        }
        XCTAssertThrowsError(try server.submitCallback("\(callback)?error=access_denied&state=\(state)"))
        XCTAssertThrowsError(try server.submitCallback("not a url"))
        XCTAssertThrowsError(try server.submitCallback("   "))
        XCTAssertFalse(server.isAnswered, "A bad paste must not end the sign-in")

        try server.submitCallback("\(callback)?code=second-try&state=\(state)")
        let resolved = try await waitTask.value
        XCTAssertEqual(resolved.code, "second-try")
    }

    func testSubmitCallbackNeedsALiveWait() async throws {
        let server = try LoopbackOAuthServer(port: 0, callbackPath: "/oauth2callback")
        let callback = "\(server.redirectURI)?code=a&state=s"
        XCTAssertThrowsError(try server.submitCallback(callback), "No wait has started yet")

        let waitTask = Task {
            try await server.waitForCallback(expectedState: "s", timeoutSeconds: 0.2)
        }
        while !server.isWaitingForCallback {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        do {
            _ = try await waitTask.value
            XCTFail("Expected the wait to time out")
        } catch {
            guard case AgentSwitchError.oauthFailed(let message) = error else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertTrue(message.contains("timed out"), message)
        }

        XCTAssertThrowsError(try server.submitCallback(callback), "The wait already expired")
    }
}
