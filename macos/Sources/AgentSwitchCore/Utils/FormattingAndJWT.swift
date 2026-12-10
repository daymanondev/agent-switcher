import Foundation

public enum AliasValidator {
    private static let regex = try! NSRegularExpression(pattern: "^[a-zA-Z0-9_-]+$")

    public static func validate(_ alias: String) throws -> String {
        let clean = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            throw AgentSwitchError.invalidAlias("Profile alias cannot be empty.")
        }
        let range = NSRange(location: 0, length: (clean as NSString).length)
        guard regex.firstMatch(in: clean, range: range) != nil else {
            throw AgentSwitchError.invalidAlias(
                "Invalid profile alias \"\(clean)\". Only letters, numbers, dashes (-), and underscores (_) are allowed."
            )
        }
        return clean
    }
}

public enum QuotaMath {
    public static func clampFraction(_ fraction: Double?) -> Double {
        guard let fraction, !fraction.isNaN, !fraction.isInfinite else {
            return 0.0
        }
        return max(0.0, min(1.0, fraction))
    }

    public static func fractionToPercentage(_ fraction: Double?) -> Int {
        let clamped = clampFraction(fraction)
        return max(0, min(100, Int((clamped * 100.0).rounded())))
    }

    /// Exact parity with `formatCountdown` in `src/core/quota.ts`.
    public static func formatCountdown(resetDate: Date?, now: Date = Date()) -> String {
        guard let resetDate else {
            return "ready"
        }
        let deltaSec = Int(floor(resetDate.timeIntervalSince(now)))
        if deltaSec <= 0 {
            return "ready"
        }
        if deltaSec < 3600 {
            let minutes = Int(ceil(Double(deltaSec) / 60.0))
            return "\(minutes)m"
        }
        if deltaSec < 86400 {
            let hours = deltaSec / 3600
            let minutes = (deltaSec % 3600) / 60
            return "\(hours)h \(minutes)m"
        }
        let days = deltaSec / 86400
        let hours = (deltaSec % 86400) / 3600
        return "\(days)d \(hours)h"
    }

    public static func parseISO8601Date(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) {
            return date
        }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: string)
    }

    public static func formatISO8601Date(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

public enum JWTDecoder {
    public static func decodePayload(_ jwt: String) -> [String: Any]? {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        guard let data = decodeBase64URL(String(segments[1])) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    public static func decodeBase64URL(_ input: String) -> Data? {
        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

public extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
