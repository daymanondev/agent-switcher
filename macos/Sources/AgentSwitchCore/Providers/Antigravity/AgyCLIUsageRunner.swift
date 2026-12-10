import Foundation

public struct AgyUsageOutput: Codable, Sendable {
    public let status: String?
    public let command: AgyUsageCommand?

    public init(status: String? = nil, command: AgyUsageCommand? = nil) {
        self.status = status
        self.command = command
    }
}

public struct AgyUsageCommand: Codable, Sendable {
    public let name: String?
    public let data: AgyUsageCommandData?

    public init(name: String? = nil, data: AgyUsageCommandData? = nil) {
        self.name = name
        self.data = data
    }
}

public struct AgyUsageCommandData: Codable, Sendable {
    public let description: String?
    public let groups: [AgyUsageGroup]?

    public init(description: String? = nil, groups: [AgyUsageGroup]? = nil) {
        self.description = description
        self.groups = groups
    }
}

public struct AgyUsageGroup: Codable, Sendable {
    public let name: String?
    public let description: String?
    public let buckets: [AgyUsageBucket]?

    public init(name: String? = nil, description: String? = nil, buckets: [AgyUsageBucket]? = nil) {
        self.name = name
        self.description = description
        self.buckets = buckets
    }
}

public struct AgyUsageBucket: Codable, Sendable {
    public let id: String?
    public let name: String?
    public let description: String?
    public let window: String?
    public let remaining_fraction: Double?
    public let reset_time: String?
    public let disabled: Bool?

    public init(
        id: String? = nil,
        name: String? = nil,
        description: String? = nil,
        window: String? = nil,
        remaining_fraction: Double? = nil,
        reset_time: String? = nil,
        disabled: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.window = window
        self.remaining_fraction = remaining_fraction
        self.reset_time = reset_time
        self.disabled = disabled
    }
}

public protocol AgyUsageRunning: Sendable {
    func fetchUsage(for payload: AntigravityPayload) async throws -> AgyUsageCommandData?
}

/// Runs `agy usage --json` inside an isolated temporary HOME with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`
/// so we obtain full Mendel-enabled quota tracks (including `gemini-weekly` & `gemini-5h`) without
/// touching the user's Keychain or `~/.gemini` directory.
public final class LocalAgyCLIUsageRunner: AgyUsageRunning, @unchecked Sendable {
    private static let statusLock = NSLock()
    private static var _lastDiagnosticStatus: String = "Not run yet"

    public static var lastDiagnosticStatus: String {
        get { statusLock.withLock { _lastDiagnosticStatus } }
        set { statusLock.withLock { _lastDiagnosticStatus = newValue } }
    }

    private let agyBinaryPath: String?
    private let timeoutSeconds: TimeInterval

    public init(agyBinaryPath: String? = nil, timeoutSeconds: TimeInterval = 30) {
        self.agyBinaryPath = agyBinaryPath
        self.timeoutSeconds = timeoutSeconds
    }

    public static func sanitizedEnvironment(
        base: [String: String],
        tempHomePath: String
    ) -> [String: String] {
        // Strict allowlist prevents ephemeral sandbox proxies (HTTPS_PROXY, SSL_CERT_FILE)
        // and leaked IDE vars (ANTIGRAVITY_*, AGY_*, JETSKI_*, GEMINI_*) from breaking `agy`.
        let allowedKeys = ["PATH", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "TMPDIR"]
        var env: [String: String] = [:]
        for key in allowedKeys {
            if let value = base[key], !value.isEmpty {
                env[key] = value
            }
        }
        env["HOME"] = tempHomePath
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        return env
    }

    public func fetchUsage(for payload: AntigravityPayload) async throws -> AgyUsageCommandData? {
        guard let binPath = AntigravityOAuthService.findAgyBinaryPath(explicitPath: agyBinaryPath) else {
            Self.lastDiagnosticStatus = "agy binary not found (HTTP fallback)"
            return nil
        }

        let fm = FileManager.default
        let tempHome = fm.temporaryDirectory.appendingPathComponent("agy-usage-\(UUID().uuidString)")
        let cliDir = tempHome.appendingPathComponent(".gemini").appendingPathComponent("antigravity-cli")
        defer { try? fm.removeItem(at: tempHome) }

        do {
            try fm.createDirectory(at: cliDir, withIntermediateDirectories: true)

            var isolatedPayload = payload
            if isolatedPayload.auth_method == nil || isolatedPayload.auth_method == "oauth" {
                isolatedPayload.auth_method = "consumer"
            }

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            let tokenData = try encoder.encode(isolatedPayload)

            let cliTokenURL = cliDir.appendingPathComponent("antigravity-oauth-token")
            let fallbackTokenURL = tempHome.appendingPathComponent(".gemini").appendingPathComponent("jetski-standalone-oauth-token")
            try AtomicFileWriter.writeAtomic(tokenData, to: cliTokenURL, permissions: 0o600)
            try AtomicFileWriter.writeAtomic(tokenData, to: fallbackTokenURL, permissions: 0o600)
        } catch {
            Self.lastDiagnosticStatus = "setup failed: \(error.localizedDescription)"
            return nil
        }

        let timeout = timeoutSeconds
        let tempHomePath = tempHome.path
        let childEnv = Self.sanitizedEnvironment(
            base: ProcessInfo.processInfo.environment,
            tempHomePath: tempHomePath
        )
        let startedAt = Date()

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: binPath)
                process.arguments = ["usage", "--json"]
                process.currentDirectoryURL = tempHome
                process.standardInput = FileHandle.nullDevice
                process.environment = childEnv

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let lock = NSLock()
                var didTimeout = false
                let timeoutItem = DispatchWorkItem {
                    lock.withLock { didTimeout = true }
                    if process.isRunning {
                        process.terminate()
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

                do {
                    try process.run()
                } catch {
                    timeoutItem.cancel()
                    Self.lastDiagnosticStatus = "launch failed: \(error.localizedDescription)"
                    continuation.resume(returning: nil)
                    return
                }

                // Drain stdout and stderr concurrently to avoid pipe buffer deadlocks.
                final class PipeBox: @unchecked Sendable {
                    var outData = Data()
                    var errData = Data()
                }
                let box = PipeBox()
                let readGroup = DispatchGroup()
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    box.outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }
                readGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    box.errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    readGroup.leave()
                }

                readGroup.wait()
                process.waitUntilExit()
                timeoutItem.cancel()

                let elapsed = Date().timeIntervalSince(startedAt)
                let timedOut = lock.withLock { didTimeout }
                if timedOut {
                    Self.lastDiagnosticStatus = String(format: "timeout after %.1fs", elapsed)
                    continuation.resume(returning: nil)
                    return
                }

                guard process.terminationStatus == 0, !box.outData.isEmpty else {
                    let errPreview = String(data: box.errData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    Self.lastDiagnosticStatus = "exit \(process.terminationStatus): \(errPreview.prefix(80))"
                    continuation.resume(returning: nil)
                    return
                }

                guard let parsed = try? JSONDecoder().decode(AgyUsageOutput.self, from: box.outData),
                      let data = parsed.command?.data else {
                    Self.lastDiagnosticStatus = "decode error (\(box.outData.count) bytes)"
                    continuation.resume(returning: nil)
                    return
                }

                Self.lastDiagnosticStatus = String(format: "CLI usage OK (%.1fs)", elapsed)
                continuation.resume(returning: data)
            }
        }
    }
}
