import Foundation

public enum AntigravityQuotaNormalizer {
    public static func normalize(
        loadCodeAssist: LoadCodeAssistResponse,
        quotaSummary: RetrieveUserQuotaSummaryResponse?,
        userQuota: RetrieveUserQuotaResponse?,
        now: Date = Date()
    ) -> AccountQuota {
        var notes: [String] = []

        let paidTierId = loadCodeAssist.paidTier?.id
        let currentTierId = loadCodeAssist.currentTier?.id
        let ineligibleTier = loadCodeAssist.ineligibleTiers?.first

        let tierId = paidTierId ?? currentTierId ?? ineligibleTier?.tierId ?? "unknown"
        let tierDisplayName = loadCodeAssist.paidTier?.name
            ?? loadCodeAssist.currentTier?.name
            ?? ineligibleTier?.tierName
            ?? (tierId == "free-tier" ? "Free Tier" : "Unknown Tier")

        let paidIds: Set<String> = ["g1-pro-tier", "g1-ultra-tier", "standard-tier", "enterprise-tier"]
        let isPaidTier = (paidTierId != nil) || (currentTierId.map { paidIds.contains($0) } ?? false)

        let projectId = loadCodeAssist.cloudaicompanionProject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasProject = !(projectId ?? "").isEmpty

        if !hasProject {
            notes.append("No Cloud AI Companion project found (unentitled or free tier account)")
        }
        if let reason = ineligibleTier?.reasonMessage, !reason.isEmpty {
            notes.append(reason)
        }

        let allBuckets = userQuota?.buckets ?? []
        let geminiOnlyBuckets = allBuckets.filter { ($0.modelId ?? "").lowercased().hasPrefix("gemini") }
        let rawGeminiBuckets = geminiOnlyBuckets.isEmpty ? allBuckets : geminiOnlyBuckets

        var totalGeminiFraction = 0.0
        var geminiCount = 0
        var earliestResetDate: Date?

        for bucket in rawGeminiBuckets {
            guard let modelId = bucket.modelId, !modelId.isEmpty else { continue }
            let frac = QuotaMath.clampFraction(bucket.remainingFraction)
            totalGeminiFraction += frac
            geminiCount += 1

            if let resetDate = QuotaMath.parseISO8601Date(bucket.resetTime), resetDate > now {
                if earliestResetDate == nil || resetDate < earliestResetDate! {
                    earliestResetDate = resetDate
                }
            }
        }

        let avgGeminiFraction = geminiCount > 0 ? QuotaMath.clampFraction(totalGeminiFraction / Double(geminiCount)) : 0.0
        let geminiWindow = QuotaWindow(
            id: "gemini-overall",
            label: "Gemini",
            remainingFraction: avgGeminiFraction,
            percentage: QuotaMath.fractionToPercentage(avgGeminiFraction),
            resetTime: earliestResetDate,
            humanCountdown: QuotaMath.formatCountdown(resetDate: earliestResetDate, now: now),
            disabled: false
        )

        let isUsable = hasProject && tierId != "free-tier" && avgGeminiFraction > 0
        let tBonus = isPaidTier ? 5.0 : 0.0

        var score = 100.0 * avgGeminiFraction + tBonus
        if avgGeminiFraction < 0.05 {
            score *= 0.10
        }
        if !isUsable && !hasProject {
            score = 0.0
        }
        let roundedScore = (score * 100.0).rounded() / 100.0

        return AccountQuota(
            tierId: tierId,
            tierDisplayName: tierDisplayName,
            isPaidTier: isPaidTier,
            isUsable: isUsable,
            isApiKey: false,
            primaryWindow: geminiWindow,
            secondaryWindow: nil,
            extraWindows: [],
            overallScore: roundedScore,
            fetchedAt: now,
            notes: notes
        )
    }

    public static func normalizeFromCLIUsage(
        usageData: AgyUsageCommandData,
        loadCodeAssist: LoadCodeAssistResponse?,
        now: Date = Date()
    ) -> AccountQuota {
        var notes: [String] = []

        let paidTierId = loadCodeAssist?.paidTier?.id
        let currentTierId = loadCodeAssist?.currentTier?.id
        let ineligibleTier = loadCodeAssist?.ineligibleTiers?.first

        let tierId = paidTierId ?? currentTierId ?? ineligibleTier?.tierId ?? "unknown"
        let tierDisplayName = loadCodeAssist?.paidTier?.name
            ?? loadCodeAssist?.currentTier?.name
            ?? ineligibleTier?.tierName
            ?? (tierId == "free-tier" ? "Free Tier" : "Antigravity")

        let paidIds: Set<String> = ["g1-pro-tier", "g1-ultra-tier", "standard-tier", "enterprise-tier"]
        let isPaidTier = (paidTierId != nil) || (currentTierId.map { paidIds.contains($0) } ?? false)

        let projectId = loadCodeAssist?.cloudaicompanionProject?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasProject = loadCodeAssist == nil ? true : !(projectId ?? "").isEmpty

        var gemini5h: QuotaWindow?
        var geminiWeekly: QuotaWindow?

        for group in usageData.groups ?? [] {
            for bucket in group.buckets ?? [] {
                let bucketId = bucket.id ?? ""
                let frac = QuotaMath.clampFraction(bucket.remaining_fraction)
                let resetDate = QuotaMath.parseISO8601Date(bucket.reset_time)
                let disabled = bucket.disabled ?? false
                let countdown = QuotaMath.formatCountdown(resetDate: resetDate, now: now)
                let pct = QuotaMath.fractionToPercentage(frac)

                switch bucketId {
                case "gemini-5h":
                    gemini5h = QuotaWindow(
                        id: bucketId,
                        label: "Gemini (5h)",
                        remainingFraction: frac,
                        percentage: pct,
                        resetTime: resetDate,
                        humanCountdown: countdown,
                        disabled: disabled
                    )
                case "gemini-weekly":
                    geminiWeekly = QuotaWindow(
                        id: bucketId,
                        label: "Gemini (Weekly)",
                        remainingFraction: frac,
                        percentage: pct,
                        resetTime: resetDate,
                        humanCountdown: countdown,
                        disabled: disabled
                    )
                default:
                    // Ignore 3P Claude/GPT buckets — user only tracks Gemini quotas on Antigravity.
                    break
                }
            }
        }

        let f5h = (gemini5h?.disabled == true) ? 0.0 : (gemini5h?.remainingFraction ?? 0.0)
        let fWeek = (geminiWeekly?.disabled == true) ? 0.0 : (geminiWeekly?.remainingFraction ?? 0.0)
        let hasAvailableQuota = f5h > 0 || fWeek > 0
        let isUsable = hasProject && tierId != "free-tier" && hasAvailableQuota

        let tBonus = isPaidTier ? 5.0 : 0.0
        var score: Double
        if gemini5h != nil && geminiWeekly != nil {
            score = 60.0 * f5h + 40.0 * fWeek + tBonus
        } else if gemini5h != nil || geminiWeekly != nil {
            score = 100.0 * max(f5h, fWeek) + tBonus
        } else {
            score = 0.0
        }

        if (gemini5h != nil && f5h < 0.05) || (geminiWeekly != nil && fWeek < 0.05) {
            score *= 0.10
        }
        if !isUsable && !hasProject {
            score = 0.0
        }
        let roundedScore = (score * 100.0).rounded() / 100.0

        if let p = gemini5h, !p.disabled, p.remainingFraction < 0.05 {
            notes.append("Gemini 5-hour quota severely depleted (< 5% remaining)")
        }
        if let s = geminiWeekly, !s.disabled, s.remainingFraction < 0.05 {
            notes.append("Gemini weekly quota severely depleted (< 5% remaining)")
        }

        return AccountQuota(
            tierId: tierId,
            tierDisplayName: tierDisplayName,
            isPaidTier: isPaidTier,
            isUsable: isUsable,
            isApiKey: false,
            primaryWindow: gemini5h,
            secondaryWindow: geminiWeekly,
            extraWindows: [],
            overallScore: roundedScore,
            fetchedAt: now,
            notes: notes
        )
    }
}

public enum ProfileScorer {
    public static let virtualTieEpsilon = 2.0

    public static func lowestBucketResetDate(_ quota: AccountQuota?) -> Date? {
        guard let quota else { return nil }
        let f5h = quota.primaryWindow?.remainingFraction ?? 1.0
        let fWeek = quota.secondaryWindow?.remainingFraction ?? 1.0

        if f5h <= fWeek, let reset5h = quota.primaryWindow?.resetTime {
            return reset5h
        }
        if let resetWeek = quota.secondaryWindow?.resetTime {
            return resetWeek
        }
        return quota.extraWindows.first?.resetTime
    }

    /// 4-step tie-breaking protocol matching `src/core/scorer.ts`:
    /// 1. Higher overallScore (difference > 2.0)
    /// 2. Earlier reset time on bottleneck bucket
    /// 3. Currently active profile
    /// 4. Alphabetical alias
    public static func isPreferred(_ lhs: AccountProfileSummary, over rhs: AccountProfileSummary) -> Bool {
        let scoreA = lhs.quota?.overallScore ?? 0.0
        let scoreB = rhs.quota?.overallScore ?? 0.0

        if abs(scoreA - scoreB) > virtualTieEpsilon {
            return scoreA > scoreB
        }

        let timeA = lowestBucketResetDate(lhs.quota)?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
        let timeB = lowestBucketResetDate(rhs.quota)?.timeIntervalSince1970 ?? Double.greatestFiniteMagnitude
        if timeA != timeB {
            return timeA < timeB
        }

        if lhs.isActive != rhs.isActive {
            return lhs.isActive
        }

        return lhs.alias.localizedCompare(rhs.alias) == .orderedAscending
    }

    public static func findBest(in profiles: [AccountProfileSummary]) -> AccountProfileSummary? {
        guard !profiles.isEmpty else { return nil }
        return profiles.sorted(by: isPreferred).first
    }
}
