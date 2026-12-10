import Foundation

public enum CodexQuotaNormalizer {
    private static let paidPlans: Set<String> = ["plus", "pro", "team", "enterprise", "business"]

    public static func formatPlanDisplayName(_ rawPlan: String?) -> String {
        guard let rawPlan, !rawPlan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "ChatGPT"
        }
        let lower = rawPlan.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "business": return "Business"
        case "free": return "Free"
        default: return rawPlan.capitalized
        }
    }

    public static func apiKeyQuota(now: Date = Date()) -> AccountQuota {
        AccountQuota(
            tierId: "apikey",
            tierDisplayName: "API Key",
            isPaidTier: true,
            isUsable: true,
            isApiKey: true,
            primaryWindow: nil,
            secondaryWindow: nil,
            extraWindows: [],
            overallScore: 15.0,
            fetchedAt: now,
            notes: ["Pay-as-you-go OpenAI API Key"]
        )
    }

    public static func normalize(
        usage: CodexUsageResponse,
        fallbackPlan: String?,
        now: Date = Date()
    ) -> AccountQuota {
        let planRaw = (usage.plan_type ?? fallbackPlan ?? "free").lowercased()
        let planDisplay = formatPlanDisplayName(planRaw)
        let isPaidTier = paidPlans.contains(planRaw)

        let rateLimit = usage.rate_limit
        let allowed = rateLimit?.allowed ?? true
        let limitReached = (rateLimit?.limit_reached ?? false)
            || (usage.spend_control?.reached ?? false)
            || (usage.credits?.overage_limit_reached ?? false)

        var notes: [String] = []
        if !allowed || limitReached {
            notes.append("Codex rate or spend limit reached")
        }

        var primaryWindow = rateLimit?.primary_window.map {
            makeWindow(id: "codex-5h", defaultLabel: "5-Hour Limit", raw: $0, now: now)
        }
        let secondaryWindow = rateLimit?.secondary_window.map {
            makeWindow(id: "codex-weekly", defaultLabel: "Weekly Limit", raw: $0, now: now)
        }

        // Business / Enterprise credit-based accounts return `rate_limit: null` + `spend_control.individual_limit`
        if primaryWindow == nil, let spend = usage.spend_control?.individual_limit {
            primaryWindow = makeSpendWindow(spend, now: now)
        }

        if let p = primaryWindow, p.remainingFraction < 0.05 {
            notes.append("Primary quota severely depleted (< 5% remaining)")
        }
        if let s = secondaryWindow, s.remainingFraction < 0.05 {
            notes.append("Weekly rolling quota severely depleted (< 5% remaining)")
        }

        let f5h = primaryWindow?.remainingFraction ?? 0.0
        let fWeek = secondaryWindow?.remainingFraction ?? 0.0
        let hasUnlimitedCredits = (usage.credits?.unlimited == true) && !limitReached
        let hasQuota = (primaryWindow != nil && f5h > 0) || (secondaryWindow != nil && fWeek > 0) || hasUnlimitedCredits
        let isUsable = allowed && !limitReached && hasQuota

        let tBonus = isPaidTier ? 5.0 : 0.0
        var score: Double
        if primaryWindow != nil && secondaryWindow != nil {
            score = 60.0 * f5h + 40.0 * fWeek + tBonus
        } else if primaryWindow != nil {
            score = 100.0 * f5h + tBonus
        } else if hasUnlimitedCredits {
            score = 100.0 + tBonus
        } else {
            score = isUsable ? tBonus : 0.0
        }

        if let primaryWindow, primaryWindow.remainingFraction < 0.05 {
            score *= 0.10
        }
        if !isUsable {
            score = 0.0
        }
        let roundedScore = (score * 100.0).rounded() / 100.0

        return AccountQuota(
            tierId: planRaw,
            tierDisplayName: planDisplay,
            isPaidTier: isPaidTier,
            isUsable: isUsable,
            isApiKey: false,
            primaryWindow: primaryWindow,
            secondaryWindow: secondaryWindow,
            extraWindows: [],
            overallScore: roundedScore,
            fetchedAt: now,
            notes: notes
        )
    }

    private static func makeSpendWindow(_ spend: CodexSpendLimitRaw, now: Date) -> QuotaWindow {
        let remainingFraction: Double
        if let remPct = spend.remaining_percent {
            remainingFraction = QuotaMath.clampFraction(remPct / 100.0)
        } else if let usedPct = spend.used_percent {
            remainingFraction = QuotaMath.clampFraction(1.0 - usedPct / 100.0)
        } else if let remStr = spend.remaining, let limStr = spend.limit,
                  let rem = Double(remStr), let lim = Double(limStr), lim > 0 {
            remainingFraction = QuotaMath.clampFraction(rem / lim)
        } else {
            remainingFraction = 0.0
        }

        let resetDate: Date?
        if let resetAt = spend.reset_at, resetAt > 0 {
            resetDate = Date(timeIntervalSince1970: resetAt)
        } else if let resetAfter = spend.reset_after_seconds, resetAfter > 0 {
            resetDate = now.addingTimeInterval(TimeInterval(resetAfter))
        } else {
            resetDate = nil
        }

        var label = "Spend Limit"
        if let remStr = spend.remaining, let limStr = spend.limit,
           let rem = Double(remStr), let lim = Double(limStr) {
            label = "Spend Limit (\(Int(rem.rounded()))/\(Int(lim.rounded())))"
        }

        return QuotaWindow(
            id: "codex-spend",
            label: label,
            remainingFraction: remainingFraction,
            percentage: QuotaMath.fractionToPercentage(remainingFraction),
            resetTime: resetDate,
            humanCountdown: QuotaMath.formatCountdown(resetDate: resetDate, now: now),
            disabled: false
        )
    }

    private static func makeWindow(
        id: String,
        defaultLabel: String,
        raw: CodexUsageWindowRaw,
        now: Date
    ) -> QuotaWindow {
        let usedFraction = QuotaMath.clampFraction((raw.used_percent ?? 0.0) / 100.0)
        let remainingFraction = QuotaMath.clampFraction(1.0 - usedFraction)

        let resetDate: Date?
        if let resetAt = raw.reset_at, resetAt > 0 {
            resetDate = Date(timeIntervalSince1970: resetAt)
        } else if let resetAfter = raw.reset_after_seconds, resetAfter > 0 {
            resetDate = now.addingTimeInterval(TimeInterval(resetAfter))
        } else {
            resetDate = nil
        }

        return QuotaWindow(
            id: id,
            label: windowLabel(seconds: raw.limit_window_seconds, fallback: defaultLabel),
            remainingFraction: remainingFraction,
            percentage: QuotaMath.fractionToPercentage(remainingFraction),
            resetTime: resetDate,
            humanCountdown: QuotaMath.formatCountdown(resetDate: resetDate, now: now),
            disabled: false
        )
    }

    private static func windowLabel(seconds: Int?, fallback: String) -> String {
        guard let seconds, seconds > 0 else { return fallback }
        if seconds == 18000 { return "5-Hour Limit" }
        if seconds == 604800 { return "Weekly Limit" }
        if seconds < 86400 { return "\(seconds / 3600)h Limit" }
        return "\(seconds / 86400)d Limit"
    }
}
