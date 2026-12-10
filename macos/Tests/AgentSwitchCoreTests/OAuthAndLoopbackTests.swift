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
}
