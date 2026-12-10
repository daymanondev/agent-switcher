import type { ProfileItemView, ProviderKind, QuotaBucketView } from '../shared/rpc.ts';
import type { QuotaBucketSummary } from './core/types.ts';
import { ProfileService } from './core/profile.ts';
import { CloudCodeClient } from './core/client.ts';
import { CodexService } from './core/codex.ts';
import { rankProfiles } from './core/scorer.ts';

function toBucketView(bucket?: QuotaBucketSummary): QuotaBucketView | undefined {
  if (!bucket) return undefined;
  return {
    bucketId: bucket.bucketId,
    displayName: bucket.displayName,
    window: bucket.window,
    remainingFraction: bucket.remainingFraction,
    percentage: bucket.percentage,
    resetTime: bucket.resetTime,
    humanCountdown: bucket.humanCountdown,
    disabled: bucket.disabled,
  };
}

export interface PluginHandlersDeps {
  profileService?: ProfileService;
  codexService?: CodexService;
  client?: CloudCodeClient;
}

/**
 * Creates pure RPC handlers backed by `ProfileService` (Antigravity) and `CodexService` (Codex).
 * Used by `plugin/index.server.ts` and tested directly by unit & E2E suites.
 */
export function createPluginHandlers(deps?: PluginHandlersDeps) {
  const getService = () => deps?.profileService ?? new ProfileService();
  const getCodex = () => deps?.codexService ?? new CodexService();

  return {
    async list(input?: { provider?: ProviderKind; fetchQuota?: boolean }) {
      try {
        const provider: ProviderKind = input?.provider ?? 'antigravity';
        const fetchQuota = input?.fetchQuota ?? true;

        if (provider === 'codex') {
          const codex = getCodex();
          const active = await codex.getActiveSession();
          if (!fetchQuota) {
            const summaries = await codex.listProfiles();
            const profiles: ProfileItemView[] = summaries.map((s) => ({
              alias: s.alias,
              email: s.email,
              isActive: s.isActive,
              isExpired: s.isExpired,
              tier: s.planLabel ?? 'ChatGPT',
              isPaidTier: s.planLabel !== 'Free',
              isUsable: true,
              score: 0,
              authMode: s.authMode,
            }));
            return {
              ok: true as const,
              activeEmail: active?.email,
              profiles,
            };
          }

          const enriched = await codex.listProfilesWithQuota();
          const profiles: ProfileItemView[] = enriched.map((s) => ({
            alias: s.alias,
            email: s.email,
            isActive: s.isActive,
            isExpired: s.isExpired,
            tier: s.quota?.planDisplayName ?? s.planLabel ?? 'ChatGPT',
            tierId: s.quota?.planId,
            isPaidTier: Boolean(s.quota?.isPaidTier),
            isUsable: Boolean(s.quota?.isUsable),
            score: s.quota?.overallScore ?? 0,
            claude5h: toBucketView(s.quota?.primary5h),
            claudeWeekly: toBucketView(s.quota?.secondaryWeekly),
            spendLimit: toBucketView(s.quota?.spendLimit),
            authMode: s.authMode,
            quotaError: s.quotaError,
            fetchedAt: s.quota?.fetchedAt,
          }));
          return {
            ok: true as const,
            activeEmail: active?.email,
            profiles,
          };
        }

        const service = getService();
        const [active, summaries] = await Promise.all([
          service.getActiveProfile(),
          service.listProfiles(),
        ]);

        const profiles: ProfileItemView[] = [];
        for (const s of summaries) {
          if (!fetchQuota) {
            profiles.push({
              alias: s.alias,
              email: s.email,
              isActive: s.isActive,
              isExpired: s.isExpired,
              tier: s.tier ?? 'unknown',
              isPaidTier: false,
              isUsable: true,
              score: 0,
            });
            continue;
          }

          try {
            const quota = await service.getProfileQuota(s.alias, deps?.client);
            profiles.push({
              alias: s.alias,
              email: s.email ?? quota.email,
              isActive: s.isActive,
              isExpired: s.isExpired,
              tier: quota.tierDisplayName,
              tierId: quota.tierId,
              isPaidTier: quota.isPaidTier,
              isUsable: quota.isUsable,
              score: quota.overallScore,
              gemini: toBucketView(quota.geminiOverall),
              gemini5h: toBucketView(quota.gemini5h),
              geminiWeekly: toBucketView(quota.geminiWeekly),
              claude5h: toBucketView(quota.claude5h),
              claudeWeekly: toBucketView(quota.claudeWeekly),
              fetchedAt: quota.fetchedAt,
            });
          } catch (err) {
            profiles.push({
              alias: s.alias,
              email: s.email,
              isActive: s.isActive,
              isExpired: s.isExpired,
              tier: s.tier ?? 'unknown',
              isPaidTier: false,
              isUsable: false,
              score: 0,
              quotaError: (err as Error).message,
            });
          }
        }

        return {
          ok: true as const,
          activeEmail: active?.email,
          profiles,
        };
      } catch (err) {
        return {
          ok: false as const,
          error: (err as Error).message,
        };
      }
    },

    async switchProfile(input?: { provider?: ProviderKind; alias?: unknown }) {
      if (!input || typeof input.alias !== 'string' || input.alias.trim().length === 0) {
        return {
          ok: false as const,
          error: 'Invalid alias parameter',
        };
      }

      try {
        const provider: ProviderKind = input.provider ?? 'antigravity';
        if (provider === 'codex') {
          const activated = await getCodex().useProfile(input.alias.trim());
          return {
            ok: true as const,
            activeProfile: activated.alias,
            email: activated.email,
          };
        }

        const service = getService();
        const activated = await service.useProfile(input.alias.trim());
        return {
          ok: true as const,
          activeProfile: activated.alias,
          email: activated.email,
        };
      } catch (err) {
        return {
          ok: false as const,
          error: (err as Error).message,
        };
      }
    },

    async switchBest(input?: { provider?: ProviderKind }) {
      try {
        const provider: ProviderKind = input?.provider ?? 'antigravity';
        if (provider === 'codex') {
          const result = await getCodex().useBestProfile();
          return {
            ok: true as const,
            activeProfile: result.profile.alias,
            email: result.profile.email,
            score: result.score,
          };
        }

        const service = getService();
        const summaries = await service.listProfiles();
        if (summaries.length === 0) {
          return {
            ok: false as const,
            error: 'No profiles available to select',
          };
        }

        const withQuota = await service.listProfilesWithQuota({ client: deps?.client });
        const ranked = rankProfiles(
          withQuota.map((s) => ({
            alias: s.alias,
            email: s.email,
            isActive: s.isActive,
            quota: s.quota,
          }))
        );
        const top = ranked[0];
        if (!top) {
          return {
            ok: false as const,
            error: 'No profiles available to select',
          };
        }

        const switched = await service.useProfile(top.alias);
        return {
          ok: true as const,
          activeProfile: switched.alias,
          email: switched.email,
          score: top.score,
        };
      } catch (err) {
        return {
          ok: false as const,
          error: (err as Error).message,
        };
      }
    },

    async saveCurrent(input?: { provider?: ProviderKind; alias?: unknown; force?: boolean }) {
      if (!input || typeof input.alias !== 'string' || input.alias.trim().length === 0) {
        return {
          ok: false as const,
          error: 'Invalid alias parameter',
        };
      }

      try {
        const provider: ProviderKind = input.provider ?? 'antigravity';
        if (provider === 'codex') {
          const saved = await getCodex().saveProfile(input.alias.trim(), { force: input.force });
          return {
            ok: true as const,
            alias: saved.alias,
            email: saved.email,
          };
        }

        const service = getService();
        const saved = await service.saveProfile(input.alias.trim(), { force: input.force });
        return {
          ok: true as const,
          alias: saved.alias,
          email: saved.email,
        };
      } catch (err) {
        return {
          ok: false as const,
          error: (err as Error).message,
        };
      }
    },

    async remove(input?: { provider?: ProviderKind; alias?: unknown }) {
      if (!input || typeof input.alias !== 'string' || input.alias.trim().length === 0) {
        return {
          ok: false as const,
          error: 'Invalid alias parameter',
        };
      }

      try {
        const provider: ProviderKind = input.provider ?? 'antigravity';
        const alias = input.alias.trim();
        const deleted =
          provider === 'codex'
            ? await getCodex().deleteProfile(alias)
            : await getService().deleteProfile(alias);

        if (!deleted) {
          return {
            ok: false as const,
            error: `Profile '${alias}' not found in Keychain`,
          };
        }
        return {
          ok: true as const,
          alias,
        };
      } catch (err) {
        return {
          ok: false as const,
          error: (err as Error).message,
        };
      }
    },
  };
}
