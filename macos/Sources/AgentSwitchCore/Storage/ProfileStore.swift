import Foundation
import Darwin

public protocol ProfileStoring: Sendable {
    var baseDirectoryURL: URL { get }
    func profileFileURL(provider: ProviderID, alias: String) throws -> URL
    func readProfileData(provider: ProviderID, alias: String) throws -> Data?
    func writeProfileData(_ data: Data, provider: ProviderID, alias: String) throws
    func deleteProfile(provider: ProviderID, alias: String) throws -> Bool
    func listAliases(provider: ProviderID) throws -> [String]
    func profileExists(provider: ProviderID, alias: String) throws -> Bool
}

public extension ProfileStoring {
    func load<T: Decodable>(_ type: T.Type, provider: ProviderID, alias: String) throws -> T? {
        guard let data = try readProfileData(provider: provider, alias: alias) else {
            return nil
        }

        if let raw = String(data: data, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(KEYRING_PREFIX) {
                return try KeyringCodec.decode(trimmed, as: T.self)
            }
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw AgentSwitchError.tokenParseError("Invalid JSON payload: \(error.localizedDescription)")
        }
    }

    func save<T: Encodable>(_ value: T, provider: ProviderID, alias: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        try writeProfileData(data, provider: provider, alias: alias)
    }

    func renameProfile(provider: ProviderID, from oldAlias: String, to newAlias: String) throws {
        let cleanOld = try AliasValidator.validate(oldAlias)
        let cleanNew = try AliasValidator.validate(newAlias)
        guard let data = try readProfileData(provider: provider, alias: cleanOld) else {
            throw AgentSwitchError.profileNotFound(cleanOld)
        }
        if cleanOld == cleanNew {
            return
        }
        if try profileExists(provider: provider, alias: cleanNew) {
            throw AgentSwitchError.profileAlreadyExists(cleanNew)
        }
        try writeProfileData(data, provider: provider, alias: cleanNew)
        _ = try deleteProfile(provider: provider, alias: cleanOld)
    }
}

/// Stores saved account profiles as atomic `0600` JSON files under:
/// `<baseDirectoryURL>/<provider>/<alias>.json`
public final class FileProfileStore: ProfileStoring, @unchecked Sendable {
    public let baseDirectoryURL: URL

    public init(baseDirectoryURL: URL? = nil) {
        self.baseDirectoryURL = baseDirectoryURL ?? Self.defaultBaseDirectoryURL()
    }

    public static func defaultBaseDirectoryURL() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let override = env["AGY_PROFILES_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let configRoot: URL
        if let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty {
            configRoot = URL(fileURLWithPath: xdg)
        } else {
            configRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config")
        }
        return configRoot
            .appendingPathComponent("agy-switcher")
            .appendingPathComponent("profiles")
    }

    public func providerDirectoryURL(for provider: ProviderID) -> URL {
        baseDirectoryURL.appendingPathComponent(provider.rawValue, isDirectory: true)
    }

    public func profileFileURL(provider: ProviderID, alias: String) throws -> URL {
        let cleanAlias = try AliasValidator.validate(alias)
        return providerDirectoryURL(for: provider)
            .appendingPathComponent("\(cleanAlias).json", isDirectory: false)
    }

    public func profileExists(provider: ProviderID, alias: String) throws -> Bool {
        let url = try profileFileURL(provider: provider, alias: alias)
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    public func readProfileData(provider: ProviderID, alias: String) throws -> Data? {
        let url = try profileFileURL(provider: provider, alias: alias)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw AgentSwitchError.fileIOError("Failed to read \(url.path): \(error.localizedDescription)")
        }
    }

    public func writeProfileData(_ data: Data, provider: ProviderID, alias: String) throws {
        let url = try profileFileURL(provider: provider, alias: alias)
        let providerDir = url.deletingLastPathComponent()

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: baseDirectoryURL, withIntermediateDirectories: true)
            _ = chmod(baseDirectoryURL.path, 0o700)
            try fm.createDirectory(at: providerDir, withIntermediateDirectories: true)
            _ = chmod(providerDir.path, 0o700)
        } catch {
            throw AgentSwitchError.fileIOError("Failed to create profile directory \(providerDir.path): \(error.localizedDescription)")
        }

        try AtomicFileWriter.writeAtomic(data, to: url, permissions: 0o600)
    }

    public func deleteProfile(provider: ProviderID, alias: String) throws -> Bool {
        let url = try profileFileURL(provider: provider, alias: alias)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return false
        }
        do {
            try fm.removeItem(at: url)
            return true
        } catch {
            throw AgentSwitchError.fileIOError("Failed to remove \(url.path): \(error.localizedDescription)")
        }
    }

    public func listAliases(provider: ProviderID) throws -> [String] {
        let providerDir = providerDirectoryURL(for: provider)
        let fm = FileManager.default
        guard fm.fileExists(atPath: providerDir.path) else {
            return []
        }

        let urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(
                at: providerDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw AgentSwitchError.fileIOError("Failed to list profiles in \(providerDir.path): \(error.localizedDescription)")
        }

        var aliases: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            guard !name.hasPrefix("."), name.hasSuffix(".json") else { continue }
            let rawAlias = String(name.dropLast(".json".lengthOfBytes(using: .utf8)))
            if let clean = try? AliasValidator.validate(rawAlias) {
                aliases.append(clean)
            }
        }
        return aliases.sorted()
    }
}
