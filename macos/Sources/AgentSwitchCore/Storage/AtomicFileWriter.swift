import Foundation
import Darwin

public enum AtomicFileWriter {
    /// Atomically writes data to `targetURL` with POSIX `0o600` permissions via a same-directory temp file + `rename(2)`.
    public static func writeAtomic(
        _ data: Data,
        to targetURL: URL,
        permissions: mode_t = 0o600
    ) throws {
        let fm = FileManager.default
        let dirURL = targetURL.deletingLastPathComponent()

        do {
            try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            throw AgentSwitchError.fileIOError("Failed to create directory \(dirURL.path): \(error.localizedDescription)")
        }

        let tempName = ".\(targetURL.lastPathComponent).tmp.\(Int(Date().timeIntervalSince1970 * 1000)).\(UUID().uuidString.prefix(8))"
        let tempURL = dirURL.appendingPathComponent(tempName)

        do {
            try data.write(to: tempURL, options: [])
            if chmod(tempURL.path, permissions) != 0 {
                let errNo = errno
                throw POSIXError(POSIXErrorCode(rawValue: errNo) ?? .EACCES)
            }
            if rename(tempURL.path, targetURL.path) != 0 {
                let errNo = errno
                throw POSIXError(POSIXErrorCode(rawValue: errNo) ?? .EIO)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            throw AgentSwitchError.fileIOError("Failed to write \(targetURL.path): \(error.localizedDescription)")
        }
    }

    public static func removeIfExists(at targetURL: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: targetURL.path) else { return }
        do {
            try fm.removeItem(at: targetURL)
        } catch {
            throw AgentSwitchError.fileIOError("Failed to remove \(targetURL.path): \(error.localizedDescription)")
        }
    }
}
