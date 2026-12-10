import Foundation

public let KEYRING_PREFIX = "go-keyring-base64:"

public protocol KeychainServicing: Sendable {
    func findGenericPassword(service: stringValue, account: String) async throws -> String?
    func addGenericPassword(service: stringValue, account: String, secret: String, updateExisting: Bool) async throws
    func deleteGenericPassword(service: stringValue, account: String) async throws -> Bool
    func listAccounts(service: stringValue, prefix: String) async throws -> [String]
}

// Keep parameter label clean as `service: String`
public typealias stringValue = String

/// Encodes and decodes `go-keyring-base64:` Keychain payloads compatible with `agy` and `agy-switcher`.
public enum KeyringCodec {
    public static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let jsonData = try encoder.encode(value)
        let base64 = jsonData.base64EncodedString()
        return "\(KEYRING_PREFIX)\(base64)"
    }

    public static func decode<T: Decodable>(_ raw: String, as type: T.Type) throws -> T {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AgentSwitchError.tokenParseError("Empty payload string")
        }

        let jsonData: Data
        if trimmed.hasPrefix(KEYRING_PREFIX) {
            let base64Part = String(trimmed.dropFirst(KEYRING_PREFIX.lengthOfBytes(using: .utf8)))
            guard let decoded = Data(base64Encoded: base64Part) else {
                throw AgentSwitchError.tokenParseError("Invalid base64 payload")
            }
            jsonData = decoded
        } else {
            guard let rawData = trimmed.data(using: .utf8) else {
                throw AgentSwitchError.tokenParseError("Invalid UTF-8 payload")
            }
            jsonData = rawData
        }

        do {
            return try JSONDecoder().decode(T.self, from: jsonData)
        } catch {
            throw AgentSwitchError.tokenParseError("Invalid JSON payload: \(error.localizedDescription)")
        }
    }
}

/// Parses `security dump-keychain` stdout to extract unique account names matching `targetService` and `prefix`.
public func parseDumpKeychainAccounts(
    _ dumpOutput: String,
    targetService: String,
    prefix: String = ""
) -> [String] {
    guard !dumpOutput.isEmpty else { return [] }

    // Split on newline followed by `class:` (matching `src/core/keychain.ts`)
    let lines = dumpOutput.components(separatedBy: .newlines)
    var entries: [String] = []
    var current: [String] = []

    for line in lines {
        if line.range(of: #"^\s*class:\s*"#, options: .regularExpression) != nil, !current.isEmpty {
            entries.append(current.joined(separator: "\n"))
            current.removeAll(keepingCapacity: true)
        }
        current.append(line)
    }
    if !current.isEmpty {
        entries.append(current.joined(separator: "\n"))
    }

    let serviceRegex = try? NSRegularExpression(
        pattern: #"(?:"svce"|0x00000007)\s*<blob>=(?:"([^"]*)"|0x([0-9a-fA-F]+))"#
    )
    let accountRegex = try? NSRegularExpression(
        pattern: #"(?:"acct"|0x00000008)\s*<blob>=(?:"([^"]*)"|0x([0-9a-fA-F]+))"#
    )

    var seen = Set<String>()
    var results: [String] = []

    for entry in entries {
        guard entry.contains(#"class: "genp""#) else { continue }
        guard let service = extractBlobAttribute(in: entry, regex: serviceRegex),
              service == targetService else {
            continue
        }
        guard let account = extractBlobAttribute(in: entry, regex: accountRegex),
              !account.isEmpty,
              account.hasPrefix(prefix) else {
            continue
        }
        if seen.insert(account).inserted {
            results.append(account)
        }
    }

    return results
}

private func extractBlobAttribute(in text: String, regex: NSRegularExpression?) -> String? {
    guard let regex else { return nil }
    let nsText = text as NSString
    let range = NSRange(location: 0, length: nsText.length)
    guard let match = regex.firstMatch(in: text, range: range) else {
        return nil
    }

    let quotedRange = match.range(at: 1)
    if quotedRange.location != NSNotFound {
        return nsText.substring(with: quotedRange)
    }

    let hexRange = match.range(at: 2)
    if hexRange.location != NSNotFound {
        let hexString = nsText.substring(with: hexRange)
        return decodeHexUTF8(hexString)
    }

    return nil
}

private func decodeHexUTF8(_ hex: String) -> String? {
    guard hex.count % 2 == 0 else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity(hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let nextIndex = hex.index(index, offsetBy: 2)
        guard let byte = UInt8(hex[index..<nextIndex], radix: 16) else {
            return nil
        }
        bytes.append(byte)
        index = nextIndex
    }
    return String(bytes: bytes, encoding: .utf8)
}

/// Shells out to `/usr/bin/security` for 100% ACL and format parity with `agy` and `agy-switcher` CLI.
public final class MacKeychainService: KeychainServicing, @unchecked Sendable {
    private let securityBin: String

    public init(securityBin: String? = nil) {
        self.securityBin = securityBin
            ?? ProcessInfo.processInfo.environment["AGY_SECURITY_BIN"]
            ?? "/usr/bin/security"
    }

    public func findGenericPassword(service: String, account: String) async throws -> String? {
        let result = try await runSecurity(args: ["find-generic-password", "-s", service, "-a", account, "-w"])
        if result.exitCode == 44 {
            return nil
        }
        guard result.exitCode == 0 else {
            throw AgentSwitchError.keychainError(
                message: "Failed to find generic password for \(service):\(account): \(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)",
                exitCode: result.exitCode
            )
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func addGenericPassword(
        service: String,
        account: String,
        secret: String,
        updateExisting: Bool = true
    ) async throws {
        var args = ["add-generic-password"]
        if updateExisting {
            args.append("-U")
        }
        args.append(contentsOf: ["-s", service, "-a", account, "-w", secret])

        let result = try await runSecurity(args: args)
        guard result.exitCode == 0 else {
            throw AgentSwitchError.keychainError(
                message: "Failed to save generic password for \(service):\(account): \(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)",
                exitCode: result.exitCode
            )
        }
    }

    public func deleteGenericPassword(service: String, account: String) async throws -> Bool {
        let result = try await runSecurity(args: ["delete-generic-password", "-s", service, "-a", account])
        if result.exitCode == 44 {
            return false
        }
        guard result.exitCode == 0 else {
            throw AgentSwitchError.keychainError(
                message: "Failed to delete generic password for \(service):\(account): \(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)",
                exitCode: result.exitCode
            )
        }
        return true
    }

    public func listAccounts(service: String, prefix: String = "") async throws -> [String] {
        let result = try await runSecurity(args: ["dump-keychain"])
        guard result.exitCode == 0 else {
            throw AgentSwitchError.keychainError(
                message: "Failed to list keychain accounts for \(service): \(result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr)",
                exitCode: result.exitCode
            )
        }
        return parseDumpKeychainAccounts(result.stdout, targetService: service, prefix: prefix)
    }

    private func runSecurity(args: [String]) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let bin = securityBin
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: bin)
                process.arguments = args

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: AgentSwitchError.keychainError(
                        message: "Unable to execute \(bin): \(error.localizedDescription)",
                        exitCode: nil
                    ))
                    return
                }

                // Read pipes before waitUntilExit to avoid pipe buffer deadlock on large dump-keychain output.
                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()

                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: (process.terminationStatus, stdout, stderr))
            }
        }
    }
}
