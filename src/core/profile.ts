import * as fs from 'node:fs/promises';
import type {
  AntigravityPayload,
  AntigravityProfile,
  ProfileSummary,
  UnifiedQuotaSummary,
  ProfileWithQuota,
} from './types.ts';
import { AgySwitcherError, ProfileNotFoundError } from './errors.ts';
import {
  type IKeychainService,
  MacKeychainService,
  encodeKeyringPayload,
  parseKeyringPayload,
} from './keychain.ts';
import {
  FileProfileStore,
  type IProfileStore,
  formatProfileJson,
  validateProfileAlias,
} from './profile-store.ts';
import {
  DEFAULT_FALLBACK_FILE_PATH,
  getDefaultFallbackFilePath,
  getDefaultCliTokenFilePath,
  normalizeAntigravityPayload,
  syncFallbackFile,
} from './fallback.ts';
import {
  isTokenExpired,
  getTokenExpiresInSeconds,
  ensureFreshPayload,
} from './token.ts';
import { CloudCodeClient, DEFAULT_CLOUDCODE_BASE_URL } from './client.ts';
import { normalizeQuotaData, normalizeCLIUsageData } from './quota.ts';
import { findBestProfile } from './scorer.ts';
import { LocalAgyCLIUsageRunner, type IAgyUsageRunner } from './agy-cli-usage.ts';


export const KEYCHAIN_SERVICE = 'gemini';
export const PRIMARY_ACCOUNT = 'antigravity';
export const PROFILE_ACCOUNT_PREFIX = 'antigravity-profile:';

export interface ProfileServiceOptions {
  keychain?: IKeychainService;
  profileStore?: IProfileStore;
  profilesDir?: string;
  fallbackPath?: string;
  cliTokenPath?: string;
  usageRunner?: IAgyUsageRunner;
}

export class ProfileService {
  private readonly keychain: IKeychainService;
  private readonly profileStore: IProfileStore;
  private readonly fallbackPath: string;
  private readonly cliTokenPath?: string;
  private readonly usageRunner?: IAgyUsageRunner;

  constructor(options?: ProfileServiceOptions) {
    this.keychain = options?.keychain ?? new MacKeychainService();
    this.profileStore = options?.profileStore ?? new FileProfileStore(options?.profilesDir);
    this.fallbackPath = options?.fallbackPath ?? getDefaultFallbackFilePath() ?? DEFAULT_FALLBACK_FILE_PATH;
    if (options?.cliTokenPath !== undefined) {
      this.cliTokenPath = options.cliTokenPath;
    } else if (options?.fallbackPath !== undefined) {
      // Preserve test isolation when an explicit fallbackPath is given without cliTokenPath
      this.cliTokenPath = undefined;
    } else {
      this.cliTokenPath = getDefaultCliTokenFilePath();
    }
    this.usageRunner = options?.usageRunner;
  }

  getProfileStore(): IProfileStore {
    return this.profileStore;
  }

  /**
   * Retrieves currently active profile from on-disk CLI/standalone token files first,
   * falling back to primary slot `gemini:antigravity` when no on-disk file is present.
   * Returns null if no active credential exists.
   */
  async getActiveProfile(): Promise<AntigravityProfile | null> {
    let payload: AntigravityPayload | null = null;

    const candidatePaths = [this.cliTokenPath, this.fallbackPath].filter(
      (p): p is string => Boolean(p)
    );
    for (const filePath of candidatePaths) {
      try {
        const rawFile = await fs.readFile(filePath, 'utf8');
        payload = parseKeyringPayload(rawFile);
        break;
      } catch {
        // Try next token location
      }
    }

    if (!payload) {
      try {
        const rawSecret = await this.keychain.findGenericPassword(
          KEYCHAIN_SERVICE,
          PRIMARY_ACCOUNT
        );
        if (rawSecret) {
          payload = parseKeyringPayload(rawSecret);
        }
      } catch {
        // Ignore Keychain read failure when Keychain is unavailable or locked
      }
    }

    if (!payload) {
      return null;
    }

    return {
      alias: 'active',
      email: payload.id_token_email,
      authMethod: payload.auth_method,
      isActive: true,
      payload,
      updatedAt: new Date().toISOString(),
    };
  }

  /**
   * Saves current active credentials under a profile alias in local folder storage.
   * Throws if profile already exists unless options.force is true.
   */
  async saveProfile(
    alias: string,
    options?: { force?: boolean }
  ): Promise<AntigravityProfile> {
    const cleanAlias = this.validateAlias(alias);

    const existing = await this.profileStore.hasProfile('antigravity', cleanAlias);
    if (existing && !options?.force) {
      throw new AgySwitcherError(
        `Profile "${cleanAlias}" already exists. Use --force to overwrite.`
      );
    }

    const activeProfile = await this.getActiveProfile();
    if (!activeProfile) {
      throw new AgySwitcherError(
        'No active profile found to save'
      );
    }

    await this.profileStore.writeProfile(
      'antigravity',
      cleanAlias,
      formatProfileJson(activeProfile.payload)
    );

    return {
      alias: cleanAlias,
      email: activeProfile.payload.id_token_email,
      authMethod: activeProfile.payload.auth_method,
      isActive: true,
      payload: activeProfile.payload,
      updatedAt: new Date().toISOString(),
    };
  }

  /**
   * Saves an explicit payload under a profile alias in local folder storage.
   */
  async saveProfileWithPayload(
    alias: string,
    payload: AntigravityPayload,
    options?: { force?: boolean }
  ): Promise<AntigravityProfile> {
    const cleanAlias = this.validateAlias(alias);

    const existing = await this.profileStore.hasProfile('antigravity', cleanAlias);
    if (existing && !options?.force) {
      throw new AgySwitcherError(
        `Profile "${cleanAlias}" already exists. Use --force to overwrite.`
      );
    }

    await this.profileStore.writeProfile(
      'antigravity',
      cleanAlias,
      formatProfileJson(payload)
    );

    const activeProfile = await this.getActiveProfile().catch(() => null);
    const isActive =
      activeProfile != null &&
      this.isPayloadMatching(activeProfile.payload, payload);

    return {
      alias: cleanAlias,
      email: payload.id_token_email,
      authMethod: payload.auth_method,
      isActive,
      payload,
      updatedAt: new Date().toISOString(),
    };
  }

  /**
   * Lists all stored profile accounts, flagging active status and expiry metadata.
   */
  async listProfiles(): Promise<ProfileSummary[]> {
    const aliases = await this.profileStore.listProfileAliases('antigravity');

    const activeProfile = await this.getActiveProfile().catch(() => null);
    const summaries: ProfileSummary[] = [];

    for (const alias of aliases) {
      const raw = await this.profileStore.readProfile('antigravity', alias);
      if (!raw) {
        continue;
      }

      try {
        const payload = parseKeyringPayload(raw);
        const isActive =
          activeProfile != null &&
          this.isPayloadMatching(activeProfile.payload, payload);

        summaries.push({
          alias,
          email: payload.id_token_email,
          isActive,
          expiresInSeconds: getTokenExpiresInSeconds(payload.token),
          isExpired: isTokenExpired(payload.token),
        });
      } catch {
        // If an entry is corrupted, still report summary with error status
        summaries.push({
          alias,
          isActive: false,
          isExpired: true,
        });
      }
    }

    // Sort active profile first, then alphabetically by alias
    return summaries.sort((a, b) => {
      if (a.isActive && !b.isActive) return -1;
      if (!a.isActive && b.isActive) return 1;
      return a.alias.localeCompare(b.alias);
    });
  }

  /**
   * Activates a saved profile by copying its credentials into primary slot `gemini:antigravity`
   * and atomically updating fallback token file(s).
   */
  async useProfile(alias: string): Promise<AntigravityProfile> {
    const cleanAlias = this.validateAlias(alias);

    const secret = await this.profileStore.readProfile('antigravity', cleanAlias);
    if (!secret) {
      throw new ProfileNotFoundError(cleanAlias);
    }

    const payload = normalizeAntigravityPayload(parseKeyringPayload(secret));

    // Synchronize fallback file(s) atomically with mode 0o600 first (always works headless)
    await syncFallbackFile(payload, this.fallbackPath, this.cliTokenPath);

    // Best-effort update of primary Keychain slot (skip if Keychain is locked/headless)
    try {
      await this.keychain.addGenericPassword(
        KEYCHAIN_SERVICE,
        PRIMARY_ACCOUNT,
        encodeKeyringPayload(payload),
        true
      );
    } catch {
      // Keychain may be locked in headless/SSH/launchd sessions; on-disk token files remain authoritative
    }

    return {
      alias: cleanAlias,
      email: payload.id_token_email,
      authMethod: payload.auth_method,
      isActive: true,
      payload,
      updatedAt: new Date().toISOString(),
    };
  }

  /**
   * Deletes a saved profile from local folder storage.
   */
  async deleteProfile(alias: string): Promise<boolean> {
    const cleanAlias = this.validateAlias(alias);
    return this.profileStore.deleteProfile('antigravity', cleanAlias);
  }

  /**
   * Fetches and normalizes quota data for a specific profile alias.
   * Uses `agy usage --json` first (in parallel with `loadCodeAssist`) when available,
   * falling back to Cloud Code HTTP APIs if CLI usage returns null or lacks Gemini buckets.
   */
  async getProfileQuota(
    alias: string,
    client?: CloudCodeClient,
    options?: { usageRunner?: IAgyUsageRunner }
  ): Promise<UnifiedQuotaSummary> {
    const cleanAlias = this.validateAlias(alias);
    const secret = await this.profileStore.readProfile('antigravity', cleanAlias);

    if (!secret) {
      throw new ProfileNotFoundError(cleanAlias);
    }

    let payload = parseKeyringPayload(secret);

    // Proactively refresh expired access token in memory only (never mutate Keychain on read)
    try {
      const { payload: freshPayload, refreshed } = await ensureFreshPayload(payload, 60);
      if (refreshed) {
        payload = freshPayload;
      }
    } catch {
      // If token refresh fails, proceed with existing token; client will handle downstream 401
    }

    const cloudClient =
      client ??
      new CloudCodeClient({
        token: payload.token,
        onTokenRefresh: (newToken) => {
          payload = { ...payload, token: newToken };
        },
      });

    if (client) {
      cloudClient.setToken(payload.token);
    }

    const hasCustomApiBaseUrl = Boolean(
      process.env.AGY_API_BASE_URL && process.env.AGY_API_BASE_URL !== DEFAULT_CLOUDCODE_BASE_URL
    );
    const activeUsageRunner =
      options?.usageRunner ??
      this.usageRunner ??
      (!client && !hasCustomApiBaseUrl ? new LocalAgyCLIUsageRunner() : undefined);

    let preloadedLoadResp = null;

    if (activeUsageRunner) {
      const [cliUsage, loadResp] = await Promise.all([
        activeUsageRunner.fetchUsage(payload).catch(() => null),
        cloudClient.loadCodeAssist().catch(() => null),
      ]);
      preloadedLoadResp = loadResp;

      const hasGeminiBucket = Boolean(
        cliUsage?.groups?.some((g) =>
          g.buckets?.some((b) => b.id === 'gemini-5h' || b.id === 'gemini-weekly')
        )
      );

      if (cliUsage && hasGeminiBucket) {
        return normalizeCLIUsageData(
          payload.id_token_email || cleanAlias,
          cliUsage,
          loadResp
        );
      }
    }

    const loadResp = preloadedLoadResp ?? (await cloudClient.loadCodeAssist());
    const project = loadResp.cloudaicompanionProject;

    let summaryResp = null;
    let quotaResp = null;

    if (project && typeof project === 'string' && project.trim() !== '') {
      [summaryResp, quotaResp] = await Promise.all([
        cloudClient.retrieveUserQuotaSummary(project).catch(() => null),
        cloudClient.retrieveUserQuota(project).catch(() => null),
      ]);
    }

    return normalizeQuotaData(
      payload.id_token_email || cleanAlias,
      loadResp,
      summaryResp,
      quotaResp
    );
  }

  /**
   * Lists all stored profile accounts enriched with their quota information.
   */
  async listProfilesWithQuota(options?: {
    client?: CloudCodeClient;
    usageRunner?: IAgyUsageRunner;
  }): Promise<Array<ProfileSummary & { quota?: UnifiedQuotaSummary }>> {
    const summaries = await this.listProfiles();
    const enriched: Array<ProfileSummary & { quota?: UnifiedQuotaSummary }> = [];

    for (const s of summaries) {
      try {
        const quota = await this.getProfileQuota(
          s.alias,
          options?.client,
          options?.usageRunner ? { usageRunner: options.usageRunner } : undefined
        );
        enriched.push({
          ...s,
          tier: quota.tierDisplayName,
          quota,
        });
      } catch {
        enriched.push({
          ...s,
          quota: undefined,
        });
      }
    }

    return enriched;
  }

  /**
   * Evaluates all stored profiles and determines the best profile based on available quota.
   */
  async getBestProfile(
    client?: CloudCodeClient,
    options?: { usageRunner?: IAgyUsageRunner }
  ): Promise<{ profile: AntigravityProfile; quota: UnifiedQuotaSummary } | null> {
    const summariesWithQuota = await this.listProfilesWithQuota({
      client,
      usageRunner: options?.usageRunner,
    });
    if (summariesWithQuota.length === 0) {
      return null;
    }

    const scorableList: ProfileWithQuota[] = summariesWithQuota.map((s) => ({
      alias: s.alias,
      email: s.email,
      isActive: s.isActive,
      quota: s.quota,
    }));

    const bestCandidate = findBestProfile(scorableList);
    if (!bestCandidate || !bestCandidate.quota) {
      return null;
    }

    const secret = await this.profileStore.readProfile('antigravity', bestCandidate.alias);
    if (!secret) {
      return null;
    }

    const payload = parseKeyringPayload(secret);
    const profile: AntigravityProfile = {
      alias: bestCandidate.alias,
      email: payload.id_token_email,
      authMethod: payload.auth_method,
      isActive: bestCandidate.isActive,
      payload,
      updatedAt: new Date().toISOString(),
    };

    return {
      profile,
      quota: bestCandidate.quota,
    };
  }

  /**
   * Automatically selects and switches to the best profile with the highest composite quota score.
   */
  async useBestProfile(
    client?: CloudCodeClient,
    options?: { usageRunner?: IAgyUsageRunner }
  ): Promise<{ profile: AntigravityProfile; previousAlias?: string; quota: UnifiedQuotaSummary }> {
    const activeProfile = await this.getActiveProfile();
    let previousAlias: string | undefined;

    if (activeProfile) {
      const summaries = await this.listProfiles();
      const matching = summaries.find((s) => s.isActive);
      previousAlias = matching?.alias;
    }

    const best = await this.getBestProfile(client, options);
    if (!best) {
      throw new AgySwitcherError('No profiles available to select');
    }

    const switchedProfile = await this.useProfile(best.profile.alias);
    return {
      profile: switchedProfile,
      previousAlias,
      quota: best.quota,
    };
  }


  /**
   * Validates alias naming rules.
   */
  private validateAlias(alias: string): string {
    return validateProfileAlias(alias);
  }

  /**
   * Determines if two payloads represent the same account.
   */
  private isPayloadMatching(a: AntigravityPayload, b: AntigravityPayload): boolean {
    if (a.token.refresh_token && b.token.refresh_token && a.token.refresh_token === b.token.refresh_token) {
      return true;
    }
    if (a.token.access_token && b.token.access_token && a.token.access_token === b.token.access_token) {
      return true;
    }
    if (a.id_token_email && b.id_token_email && a.id_token_email === b.id_token_email) {
      return true;
    }
    return false;
  }
}
