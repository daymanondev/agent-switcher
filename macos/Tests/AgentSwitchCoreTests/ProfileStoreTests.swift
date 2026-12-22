import XCTest
@testable import AgentSwitchCore

final class ProfileStoreTests: XCTestCase {
    func testFileProfileStoreCRUDPermissionsRenameAndCodecs() throws {
        let tempDir = try TestFixtures.tempDirectory(prefix: "profile-store-test")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profilesRoot = tempDir.appendingPathComponent("profiles")
        let store = FileProfileStore(baseDirectoryURL: profilesRoot)

        XCTAssertEqual(try store.listAliases(provider: .codex), [])
        XCTAssertFalse(try store.profileExists(provider: .codex, alias: "work"))

        struct SamplePayload: Codable, Equatable {
            let email: String
            let token: String
        }

        let sample = SamplePayload(email: "work@example.com", token: "tok-123")
        try store.save(sample, provider: .codex, alias: "work")

        XCTAssertTrue(try store.profileExists(provider: .codex, alias: "work"))
        XCTAssertEqual(try store.load(SamplePayload.self, provider: .codex, alias: "work"), sample)

        let fileURL = try store.profileFileURL(provider: .codex, alias: "work")
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let providerDir = store.providerDirectoryURL(for: .codex)
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: providerDir.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // Tolerates go-keyring-base64: encoded file contents for backward compatibility
        let encodedLegacy = try KeyringCodec.encode(SamplePayload(email: "legacy@example.com", token: "tok-legacy"))
        try store.writeProfileData(Data(encodedLegacy.utf8), provider: .codex, alias: "legacy")
        let decodedLegacy = try store.load(SamplePayload.self, provider: .codex, alias: "legacy")
        XCTAssertEqual(decodedLegacy?.email, "legacy@example.com")

        // Ignores dotfiles & non-json files in directory listing
        try Data("junk".utf8).write(to: providerDir.appendingPathComponent(".DS_Store"))
        try Data("note".utf8).write(to: providerDir.appendingPathComponent("readme.txt"))
        XCTAssertEqual(try store.listAliases(provider: .codex), ["legacy", "work"])

        // Rename moves file and removes old alias
        try store.renameProfile(provider: .codex, from: "work", to: "primary")
        XCTAssertFalse(try store.profileExists(provider: .codex, alias: "work"))
        XCTAssertTrue(try store.profileExists(provider: .codex, alias: "primary"))

        // Rejects path traversal aliases
        XCTAssertThrowsError(try store.profileFileURL(provider: .codex, alias: "../escape"))
        XCTAssertThrowsError(try store.profileFileURL(provider: .codex, alias: "a/b"))

        XCTAssertTrue(try store.deleteProfile(provider: .codex, alias: "primary"))
        XCTAssertFalse(try store.deleteProfile(provider: .codex, alias: "primary"))
    }
}
