import Foundation

public enum ClaudeQuotaNormalizer {
    public static func formatPlanDisplayName(
        subscriptionType: String?,
        rateLimitTier: String?
    ) -> String {
        let tierLower = (rateLimitTier ?? "").lowercased()
        if tierLower.contains("max_20x") || tierLower.contains("20x") {
            return "Claude Max 20x"
        }
        if tierLower.contains("max_5x") || tierLower.contains("5x") {
            return "Claude Max 5x"
        }

        switch (subscriptionType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "max": return "Claude Max"
        case "pro": return "Claude Pro"
        case "team": return "Claude Team"
        case "enterprise": return "Claude Enterprise"
        case "free": return "Claude Free"
        case "": return "Claude OAuth"
        default:
            let clean = subscriptionType!.trimmingCharacters(in: .whitespacesAndNewlines)
            return "Claude \(clean.prefix(1).uppercased())\(clean.dropFirst())"
        }
    }

    public static func normalize(
        usage: ClaudeUsageResponse,
        payload: ClaudeProfilePayload,
        now: Date = Date()
    ) -> AccountQuota {
        let primaryWindow = usage.five_hour.map {
            normalizeWindow(id: "claude-5h", label: "Claude (5h)", raw: $0, now: now)
        }
        let secondaryWindow = usage.seven_day.map {
            normalizeWindow(id: "claude-weekly", label: "Claude (Weekly)", raw: $0, now: now)
        }

        var extras: [QuotaWindow] = []
        if let sonnet = usage.seven_day_sonnet {
            extras.append(normalizeWindow(
                id: "claude-sonnet-weekly",
                label: "Sonnet (Weekly)",
                raw: sonnet,
                now: now
            ))
        }
        if let opus = usage.seven_day_opus {
            extras.append(normalizeWindow(
                id: "claude-opus-weekly",
                label: "Opus (Weekly)",
                raw: opus,
                now: now
            ))
        }

        let primaryFrac = primaryWindow?.remainingFraction
        let secondaryFrac = secondaryWindow?.remainingFraction

        let isUsable: Bool = {
            if let p = primaryFrac, p <= 0 { return false }
            if let s = secondaryFrac, s <= 0 { return false }
            return primaryFrac != nil || secondaryFrac != nil
        }()

        let overallScore: Double = {
            if !isUsable { return 0 }
            switch (primaryFrac, secondaryFrac) {
            case let (p?, s?):
                return (0.60 * p + 0.40 * s) * 100.0
            case let (p?, nil):
                return p * 100.0
            case let (nil, s?):
                return s * 100.0
            case (nil, nil):
                return 0
            }
        }()

        let planDisplay = formatPlanDisplayName(
            subscriptionType: payload.claudeAiOauth.subscriptionType,
            rateLimitTier: payload.claudeAiOauth.rateLimitTier
        )

        return AccountQuota(
            tierId: payload.claudeAiOauth.subscriptionType ?? "oauth",
            tierDisplayName: planDisplay,
            isPaidTier: (payload.claudeAiOauth.subscriptionType ?? "").lowercased() != "free",
            isUsable: isUsable,
            isApiKey: false,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            extraWindows: extras,
            overallScore: overallScore,
            fetchedAt: now
        )
    }

    private static func normalizeWindow(
        id: String,
        label: String,
        raw: ClaudeUsageWindowRaw,
        now: Date
    ) -> QuotaWindow {
        let usedPct = raw.utilization ?? 0
        let remainingFraction = QuotaMath.clampFraction((100.0 - usedPct) / 100.0)
        let resetDate = QuotaMath.parseISO8601Date(raw.resets_at)
        let countdown = resetDate.map { QuotaMath.formatCountdown(resetDate: $0, now: now) } ?? "unknown"

        return QuotaWindow(
            id: id,
            label: label,
            remainingFraction: remainingFraction,
            percentage: QuotaMath.fractionToPercentage(remainingFraction),
            resetTime: resetDate,
            humanCountdown: countdown,
            disabled: false
        )
    }
}
