import * as crypto from 'node:crypto';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import { AgySwitcherError, ProfileNotFoundError, TokenRefreshError } from './errors.ts';
import {
  type IKeychainService,
  KEYRING_PREFIX,
  MacKeychainService,
} from './keychain.ts';
import { clampFraction, formatCountdown, fractionToPercentage } from './quota.ts';
import type { QuotaBucketSummary } from './types.ts';

export const CODEX_KEYCHAIN_SERVICE = 'codex-switcher';
export const CODEX_PROFILE_PREFIX = 'codex-profile:';
export const CODEX_OAUTH_CLIENT_ID = 'app_EMoamEEZ73f0CkXaXp7hrann';
export const CODEX_TOKEN_URL = 'https://auth.openai.com/oauth/token';
export const CODEX_USAGE_URL = 'https://chatgpt.com/backend-api/wham/usage';

const PAID_PLANS = new Set(['plus', 'pro', 'team', 'enterprise', 'business']);

export interface CodexTokens {
  id_token?: string;
  access_token: string;
  refresh_token?: string;
  account_id?: string;
}

export interface CodexAuthPayload {
  auth_mode?: string | null;
  OPENAI_API_KEY?: string | null;
  tokens?: CodexTokens | null;
  last_refresh?: string | null;
}

export interface CodexIdentity {
  email?: string;
  name?: string;
  planType?: string;
  accountId?: string;
  expiresAtMs?: number;
}

export interface CodexUsageWindowRaw {
  used_percent?: number;
  limit_window_seconds?: number;
  reset_after_seconds?: number;
  reset_at?: number;
}

export interface CodexSpendLimitRaw {
  unit?: string;
  limit?: string;
  used?: string;
  remaining?: string;
  used_percent?: number;
  remaining_percent?: number;
  reset_after_seconds?: number;
  reset_at?: number;
}

export interface CodexUsageResponse {
  user_id?: string;
  account_id?: string;
  email?: string;
  plan_type?: string;
  rate_limit?: {
    allowed?: boolean;
    limit_reached?: boolean;
    primary_window?: CodexUsageWindowRaw | null;
    secondary_window?: CodexUsageWindowRaw | null;
  } | null;
  spend_control?: {
    reached?: boolean;
    individual_limit?: CodexSpendLimitRaw | null;
  } | null;
  credits?: {
    has_credits?: boolean;
    unlimited?: boolean;
    overage_limit_reached?: boolean;
  } | null;
}

export interface CodexQuotaSummary {
  email?: string;
  planId: string;
  planDisplayName: string;
  isPaidTier: boolean;
  isUsable: boolean;
  isApiKey: boolean;
  primary5h?: QuotaBucketSummary;
  secondaryWeekly?: QuotaBucketSummary;
  spendLimit?: QuotaBucketSummary;
  overallScore: number;
  fetchedAt: string;
  notes?: string[];
}

export interface CodexProfileSummary {
  alias: string;
  email?: string;
  planLabel?: string;
  authMode?: string;
  isActive: boolean;
  isExpired: boolean;
}

export interface CodexProfileWithQuota extends CodexProfileSummary {
  quota?: CodexQuotaSummary;
  quotaError?: string;
}

export function getDefaultCodexAuthPath(): string {
  const codexHome = process.env.CODEX_HOME?.trim();
  if (codexHome) {
    return path.join(codexHome, 'auth.json');
  }
  return path.join(os.homedir(), '.codex', 'auth.json');
}

export function isCodexApiKeyMode(payload: CodexAuthPayload): boolean {
  const key = payload.OPENAI_API_KEY?.trim();
  if (!key) return false;
  return !payload.tokens || payload.auth_mode === 'apikey';
}

export function decodeJwtPayload(jwt?: string): Record<string, unknown> | null {
  if (!jwt || typeof jwt !== 'string') return null;
  const parts = jwt.split('.');
  if (parts.length < 2) return null;
  try {
    const base64 = parts[1].replace(/-/g, '+').replace(/_/g, '/');
    const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4);
    const json = Buffer.from(padded, 'base64').toString('utf8');
    const parsed = JSON.parse(json);
    return parsed && typeof parsed === 'object' ? (parsed as Record<string, unknown>) : null;
  } catch {
    return null;
  }
}

export function extractCodexIdentity(payload: CodexAuthPayload): CodexIdentity {
  const idClaims = decodeJwtPayload(payload.tokens?.id_token);
  const accessClaims = decodeJwtPayload(payload.tokens?.access_token);

  const email =
    (typeof idClaims?.email === 'string' ? idClaims.email : undefined) ??
    (typeof accessClaims?.email === 'string' ? accessClaims.email : undefined);
  const name = typeof idClaims?.name === 'string' ? idClaims.name : undefined;

  const idAuth = idClaims?.['https://api.openai.com/auth'] as Record<string, unknown> | undefined;
  const accessAuth = accessClaims?.['https://api.openai.com/auth'] as Record<string, unknown> | undefined;

  const planType =
    (typeof idAuth?.chatgpt_plan_type === 'string' ? idAuth.chatgpt_plan_type : undefined) ??
    (typeof accessAuth?.chatgpt_plan_type === 'string' ? accessAuth.chatgpt_plan_type : undefined);

  const accountId =
    payload.tokens?.account_id ??
    (typeof idAuth?.chatgpt_account_id === 'string' ? idAuth.chatgpt_account_id : undefined) ??
    (typeof accessAuth?.chatgpt_account_id === 'string' ? accessAuth.chatgpt_account_id : undefined);

  const exp = typeof accessClaims?.exp === 'number' ? accessClaims.exp * 1000 : undefined;

  return { email, name, planType, accountId, expiresAtMs: exp };
}

export function formatCodexPlanName(rawPlan?: string): string {
  const clean = rawPlan?.trim().toLowerCase();
  if (!clean) return 'ChatGPT';
  switch (clean) {
    case 'plus':
      return 'Plus';
    case 'pro':
      return 'Pro';
    case 'team':
      return 'Team';
    case 'enterprise':
      return 'Enterprise';
    case 'business':
      return 'Business';
    case 'free':
      return 'Free';
    default:
      return clean.charAt(0).toUpperCase() + clean.slice(1);
  }
}

export function encodeCodexKeyringPayload(payload: CodexAuthPayload): string {
  const jsonStr = JSON.stringify(payload);
  return `${KEYRING_PREFIX}${Buffer.from(jsonStr, 'utf8').toString('base64')}`;
}

export function parseCodexKeyringPayload(raw: string): CodexAuthPayload {
  const trimmed = raw?.trim();
  if (!trimmed) {
    throw new AgySwitcherError('Empty Codex credential payload');
  }
  const jsonStr = trimmed.startsWith(KEYRING_PREFIX)
    ? Buffer.from(trimmed.slice(KEYRING_PREFIX.length), 'base64').toString('utf8')
    : trimmed;
  let parsed: unknown;
  try {
    parsed = JSON.parse(jsonStr);
  } catch (err) {
    throw new AgySwitcherError(`Invalid Codex JSON payload: ${(err as Error).message}`);
  }
  if (!parsed || typeof parsed !== 'object') {
    throw new AgySwitcherError('Codex payload must be a JSON object');
  }
  return parsed as CodexAuthPayload;
}

export function isCodexTokenExpired(payload: CodexAuthPayload, bufferSeconds = 60): boolean {
  if (isCodexApiKeyMode(payload)) return false;
  if (!payload.tokens?.access_token) return true;
  const id = extractCodexIdentity(payload);
  if (typeof id.expiresAtMs === 'number') {
    return id.expiresAtMs <= Date.now() + bufferSeconds * 1000;
  }
  if (payload.last_refresh) {
    const refreshedMs = Date.parse(payload.last_refresh);
    if (!Number.isNaN(refreshedMs)) {
      return Date.now() - refreshedMs >= 55 * 60 * 1000;
    }
  }
  return false;
}

export async function writeCodexAuthFileAtomic(payload: CodexAuthPayload, targetPath: string): Promise<void> {
  const dir = path.dirname(targetPath);
  await fs.mkdir(dir, { recursive: true });
  const tempPath = path.join(
    dir,
    `.${path.basename(targetPath)}.tmp.${Date.now()}.${crypto.randomBytes(6).toString('hex')}`
  );
  const ordered = {
    OPENAI_API_KEY: payload.OPENAI_API_KEY ?? null,
    auth_mode: payload.auth_mode ?? null,
    last_refresh: payload.last_refresh ?? null,
    tokens: payload.tokens ?? null,
  };
  const content = `${JSON.stringify(ordered, null, 2)}\n`;
  try {
    await fs.writeFile(tempPath, content, { mode: 0o600, encoding: 'utf8' });
    await fs.chmod(tempPath, 0o600);
    await fs.rename(tempPath, targetPath);
  } catch (err) {
    await fs.unlink(tempPath).catch(() => {});
    throw err;
  }
}

export interface CodexFetchOptions {
  fetchFn?: typeof fetch;
  tokenUrl?: string;
  usageUrl?: string;
  clientId?: string;
}

export async function refreshCodexTokens(
  payload: CodexAuthPayload,
  options: CodexFetchOptions = {}
): Promise<CodexAuthPayload> {
  const refreshToken = payload.tokens?.refresh_token;
  if (!refreshToken) {
    throw new TokenRefreshError('Missing refresh_token in Codex auth payload');
  }

  const fetchFn = options.fetchFn ?? globalThis.fetch;
  const tokenUrl = options.tokenUrl ?? process.env.CODEX_TOKEN_URL ?? CODEX_TOKEN_URL;
  const clientId = options.clientId ?? process.env.CODEX_OAUTH_CLIENT_ID ?? CODEX_OAUTH_CLIENT_ID;

  const body = new URLSearchParams({
    grant_type: 'refresh_token',
    client_id: clientId,
    refresh_token: refreshToken,
  });

  const resp = await fetchFn(tokenUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: body.toString(),
  });

  if (!resp.ok) {
    const text = await resp.text().catch(() => '');
    throw new TokenRefreshError(`Codex token refresh failed (HTTP ${resp.status}): ${text}`, resp.status);
  }

  const data = (await resp.json()) as {
    access_token: string;
    refresh_token?: string;
    id_token?: string;
  };

  const nextTokens: CodexTokens = {
    access_token: data.access_token,
    refresh_token: data.refresh_token ?? refreshToken,
    id_token: data.id_token ?? payload.tokens?.id_token,
    account_id: payload.tokens?.account_id,
  };

  const nextPayload: CodexAuthPayload = {
    auth_mode: payload.auth_mode ?? 'chatgpt',
    OPENAI_API_KEY: null,
    tokens: nextTokens,
    last_refresh: new Date().toISOString(),
  };

  if (!nextTokens.account_id) {
    nextTokens.account_id = extractCodexIdentity(nextPayload).accountId;
  }

  return nextPayload;
}

export async function fetchCodexUsage(
  payload: CodexAuthPayload,
  options: CodexFetchOptions & { onPayloadRefreshed?: (updated: CodexAuthPayload) => Promise<void> | void } = {}
): Promise<CodexUsageResponse> {
  const fetchFn = options.fetchFn ?? globalThis.fetch;
  const usageUrl = options.usageUrl ?? process.env.CODEX_USAGE_URL ?? CODEX_USAGE_URL;

  let current = payload;
  if (isCodexTokenExpired(current, 60) && current.tokens?.refresh_token) {
    current = await refreshCodexTokens(current, options);
    if (options.onPayloadRefreshed) {
      await options.onPayloadRefreshed(current);
    }
  }

  const doRequest = async (p: CodexAuthPayload): Promise<Response> => {
    if (!p.tokens?.access_token) {
      throw new TokenRefreshError('Missing Codex access_token');
    }
    const headers: Record<string, string> = {
      Accept: 'application/json',
      Authorization: `Bearer ${p.tokens.access_token}`,
    };
    const accountId = p.tokens.account_id ?? extractCodexIdentity(p).accountId;
    if (accountId) {
      headers['ChatGPT-Account-Id'] = accountId;
    }
    return fetchFn(usageUrl, { method: 'GET', headers });
  };

  let resp = await doRequest(current);
  if (resp.status === 401 && current.tokens?.refresh_token) {
    current = await refreshCodexTokens(current, options);
    if (options.onPayloadRefreshed) {
      await options.onPayloadRefreshed(current);
    }
    resp = await doRequest(current);
  }

  if (!resp.ok) {
    const text = await resp.text().catch(() => '');
    throw new AgySwitcherError(`Codex usage API failed with HTTP ${resp.status}${text ? `: ${text}` : ''}`);
  }

  return (await resp.json()) as CodexUsageResponse;
}

function makeWindowSummary(
  id: string,
  fallbackLabel: string,
  raw: CodexUsageWindowRaw,
  now: Date
): QuotaBucketSummary {
  const usedFraction = clampFraction((raw.used_percent ?? 0) / 100);
  const remainingFraction = clampFraction(1 - usedFraction);

  let resetIso: string | undefined;
  if (typeof raw.reset_at === 'number' && raw.reset_at > 0) {
    resetIso = new Date(raw.reset_at * 1000).toISOString();
  } else if (typeof raw.reset_after_seconds === 'number' && raw.reset_after_seconds > 0) {
    resetIso = new Date(now.getTime() + raw.reset_after_seconds * 1000).toISOString();
  }

  let label = fallbackLabel;
  if (raw.limit_window_seconds === 18000) label = '5-Hour Limit';
  else if (raw.limit_window_seconds === 604800) label = 'Weekly Limit';

  return {
    bucketId: id,
    displayName: label,
    window: id === 'codex-weekly' ? 'weekly' : '5h',
    remainingFraction,
    percentage: fractionToPercentage(remainingFraction),
    resetTime: resetIso,
    humanCountdown: formatCountdown(resetIso, now),
    disabled: false,
  };
}

function makeSpendSummary(spend: CodexSpendLimitRaw, now: Date): QuotaBucketSummary {
  let remainingFraction = 0;
  if (typeof spend.remaining_percent === 'number') {
    remainingFraction = clampFraction(spend.remaining_percent / 100);
  } else if (typeof spend.used_percent === 'number') {
    remainingFraction = clampFraction(1 - spend.used_percent / 100);
  } else if (spend.remaining != null && spend.limit != null) {
    const rem = Number(spend.remaining);
    const lim = Number(spend.limit);
    if (!Number.isNaN(rem) && !Number.isNaN(lim) && lim > 0) {
      remainingFraction = clampFraction(rem / lim);
    }
  }

  let resetIso: string | undefined;
  if (typeof spend.reset_at === 'number' && spend.reset_at > 0) {
    resetIso = new Date(spend.reset_at * 1000).toISOString();
  } else if (typeof spend.reset_after_seconds === 'number' && spend.reset_after_seconds > 0) {
    resetIso = new Date(now.getTime() + spend.reset_after_seconds * 1000).toISOString();
  }

  let displayName = 'Spend Limit';
  if (spend.remaining != null && spend.limit != null) {
    const rem = Number(spend.remaining);
    const lim = Number(spend.limit);
    if (!Number.isNaN(rem) && !Number.isNaN(lim)) {
      displayName = `Spend Limit (${Math.round(rem)}/${Math.round(lim)})`;
    }
  }

  return {
    bucketId: 'codex-spend',
    displayName,
    window: 'spend',
    remainingFraction,
    percentage: fractionToPercentage(remainingFraction),
    resetTime: resetIso,
    humanCountdown: formatCountdown(resetIso, now),
    disabled: false,
  };
}

export function codexApiKeyQuota(now: Date = new Date()): CodexQuotaSummary {
  return {
    planId: 'apikey',
    planDisplayName: 'API Key',
    isPaidTier: true,
    isUsable: true,
    isApiKey: true,
    overallScore: 15.0,
    fetchedAt: now.toISOString(),
    notes: ['Pay-as-you-go OpenAI API Key'],
  };
}

export function normalizeCodexQuota(
  usage: CodexUsageResponse,
  fallbackPlan?: string,
  now: Date = new Date()
): CodexQuotaSummary {
  const planId = (usage.plan_type ?? fallbackPlan ?? 'free').toLowerCase();
  const planDisplayName = formatCodexPlanName(planId);
  const isPaidTier = PAID_PLANS.has(planId);

  const allowed = usage.rate_limit?.allowed ?? true;
  const limitReached =
    Boolean(usage.rate_limit?.limit_reached) ||
    Boolean(usage.spend_control?.reached) ||
    Boolean(usage.credits?.overage_limit_reached);

  const notes: string[] = [];
  if (!allowed || limitReached) {
    notes.push('Codex rate or spend limit reached');
  }

  const primary5h = usage.rate_limit?.primary_window
    ? makeWindowSummary('codex-5h', '5-Hour Limit', usage.rate_limit.primary_window, now)
    : undefined;
  const secondaryWeekly = usage.rate_limit?.secondary_window
    ? makeWindowSummary('codex-weekly', 'Weekly Limit', usage.rate_limit.secondary_window, now)
    : undefined;
  const spendLimit =
    !primary5h && usage.spend_control?.individual_limit
      ? makeSpendSummary(usage.spend_control.individual_limit, now)
      : undefined;

  const effectivePrimary = primary5h ?? spendLimit;
  const f5h = effectivePrimary?.remainingFraction ?? 0;
  const fWeek = secondaryWeekly?.remainingFraction ?? 0;
  const hasUnlimited = Boolean(usage.credits?.unlimited) && !limitReached;
  const hasQuota = (effectivePrimary != null && f5h > 0) || (secondaryWeekly != null && fWeek > 0) || hasUnlimited;
  const isUsable = allowed && !limitReached && hasQuota;

  const bonus = isPaidTier ? 5.0 : 0.0;
  let score: number;
  if (effectivePrimary && secondaryWeekly) {
    score = 60.0 * f5h + 40.0 * fWeek + bonus;
  } else if (effectivePrimary) {
    score = 100.0 * f5h + bonus;
  } else if (hasUnlimited) {
    score = 100.0 + bonus;
  } else {
    score = isUsable ? bonus : 0.0;
  }

  if (effectivePrimary && f5h < 0.05) {
    score *= 0.1;
  }
  if (!isUsable) {
    score = 0.0;
  }

  return {
    email: usage.email,
    planId,
    planDisplayName,
    isPaidTier,
    isUsable,
    isApiKey: false,
    primary5h,
    secondaryWeekly,
    spendLimit,
    overallScore: Math.round(score * 100) / 100,
    fetchedAt: now.toISOString(),
    notes: notes.length > 0 ? notes : undefined,
  };
}

export interface CodexServiceOptions extends CodexFetchOptions {
  keychain?: IKeychainService;
  authFilePath?: string;
}

export class CodexService {
  private readonly keychain: IKeychainService;
  private readonly authFilePath: string;
  private readonly fetchOptions: CodexFetchOptions;

  constructor(options: CodexServiceOptions = {}) {
    this.keychain = options.keychain ?? new MacKeychainService();
    this.authFilePath = options.authFilePath ?? getDefaultCodexAuthPath();
    this.fetchOptions = {
      fetchFn: options.fetchFn,
      tokenUrl: options.tokenUrl,
      usageUrl: options.usageUrl,
      clientId: options.clientId,
    };
  }

  private validateAlias(alias: string): string {
    const clean = alias?.trim();
    if (!clean) {
      throw new AgySwitcherError('Profile alias cannot be empty');
    }
    if (!/^[a-zA-Z0-9_-]+$/.test(clean)) {
      throw new AgySwitcherError(
        `Invalid profile alias "${clean}". Only alphanumeric characters, dashes, and underscores are allowed.`
      );
    }
    return clean;
  }

  private async readActivePayload(): Promise<CodexAuthPayload | null> {
    try {
      const text = await fs.readFile(this.authFilePath, 'utf8');
      return JSON.parse(text) as CodexAuthPayload;
    } catch {
      return null;
    }
  }

  private isMatching(active: CodexAuthPayload, candidate: CodexAuthPayload): boolean {
    if (isCodexApiKeyMode(active) && isCodexApiKeyMode(candidate)) {
      return Boolean(active.OPENAI_API_KEY && active.OPENAI_API_KEY === candidate.OPENAI_API_KEY);
    }
    if (
      active.tokens?.refresh_token &&
      candidate.tokens?.refresh_token &&
      active.tokens.refresh_token === candidate.tokens.refresh_token
    ) {
      return true;
    }
    const idA = extractCodexIdentity(active);
    const idB = extractCodexIdentity(candidate);
    if (idA.accountId && idB.accountId && idA.accountId === idB.accountId) {
      if (idA.email && idB.email) return idA.email === idB.email;
      return true;
    }
    if (
      active.tokens?.access_token &&
      candidate.tokens?.access_token &&
      active.tokens.access_token === candidate.tokens.access_token
    ) {
      return true;
    }
    return false;
  }

  private maskApiKey(key?: string | null): string | undefined {
    if (!key) return undefined;
    if (key.length < 8) return key;
    return `${key.slice(0, 7)}…${key.slice(-4)}`;
  }

  async getActiveSession(): Promise<{ email?: string; matchedAlias?: string; authMode?: string; planLabel?: string } | null> {
    const active = await this.readActivePayload();
    if (!active) return null;
    const profiles = await this.listProfiles().catch(() => []);
    const matched = profiles.find((p) => p.isActive);
    const id = extractCodexIdentity(active);
    return {
      email: id.email ?? (isCodexApiKeyMode(active) ? this.maskApiKey(active.OPENAI_API_KEY) : undefined),
      matchedAlias: matched?.alias,
      authMode: active.auth_mode ?? (isCodexApiKeyMode(active) ? 'apikey' : 'chatgpt'),
      planLabel: isCodexApiKeyMode(active) ? 'API Key' : id.planType ? formatCodexPlanName(id.planType) : undefined,
    };
  }

  async saveProfile(alias: string, options?: { force?: boolean }): Promise<CodexProfileSummary> {
    const cleanAlias = this.validateAlias(alias);
    const account = `${CODEX_PROFILE_PREFIX}${cleanAlias}`;
    const existing = await this.keychain.findGenericPassword(CODEX_KEYCHAIN_SERVICE, account);
    if (existing && !options?.force) {
      throw new AgySwitcherError(`Codex profile "${cleanAlias}" already exists. Use --force to overwrite.`);
    }

    const active = await this.readActivePayload();
    if (!active) {
      throw new AgySwitcherError(`No active Codex session found at ${this.authFilePath}`);
    }

    await this.keychain.addGenericPassword(
      CODEX_KEYCHAIN_SERVICE,
      account,
      encodeCodexKeyringPayload(active),
      true
    );

    const id = extractCodexIdentity(active);
    return {
      alias: cleanAlias,
      email: id.email ?? (isCodexApiKeyMode(active) ? this.maskApiKey(active.OPENAI_API_KEY) : undefined),
      planLabel: isCodexApiKeyMode(active) ? 'API Key' : id.planType ? formatCodexPlanName(id.planType) : undefined,
      authMode: active.auth_mode ?? (isCodexApiKeyMode(active) ? 'apikey' : 'chatgpt'),
      isActive: true,
      isExpired: isCodexTokenExpired(active, 60),
    };
  }

  async saveApiKeyProfile(alias: string, apiKey: string, options?: { force?: boolean }): Promise<CodexProfileSummary> {
    const cleanAlias = this.validateAlias(alias);
    const cleanKey = apiKey?.trim();
    if (!cleanKey) {
      throw new AgySwitcherError('API key cannot be empty');
    }
    const account = `${CODEX_PROFILE_PREFIX}${cleanAlias}`;
    const existing = await this.keychain.findGenericPassword(CODEX_KEYCHAIN_SERVICE, account);
    if (existing && !options?.force) {
      throw new AgySwitcherError(`Codex profile "${cleanAlias}" already exists. Use --force to overwrite.`);
    }

    const payload: CodexAuthPayload = {
      auth_mode: 'apikey',
      OPENAI_API_KEY: cleanKey,
      tokens: null,
      last_refresh: null,
    };
    await this.keychain.addGenericPassword(
      CODEX_KEYCHAIN_SERVICE,
      account,
      encodeCodexKeyringPayload(payload),
      true
    );

    const active = await this.readActivePayload();
    return {
      alias: cleanAlias,
      email: this.maskApiKey(cleanKey),
      planLabel: 'API Key',
      authMode: 'apikey',
      isActive: active ? this.isMatching(active, payload) : false,
      isExpired: false,
    };
  }

  async listProfiles(): Promise<CodexProfileSummary[]> {
    const accounts = await this.keychain.listAccounts(CODEX_KEYCHAIN_SERVICE, CODEX_PROFILE_PREFIX);
    const active = await this.readActivePayload();
    const summaries: CodexProfileSummary[] = [];

    for (const account of accounts) {
      if (!account.startsWith(CODEX_PROFILE_PREFIX)) continue;
      const alias = account.slice(CODEX_PROFILE_PREFIX.length);
      const secret = await this.keychain.findGenericPassword(CODEX_KEYCHAIN_SERVICE, account);
      if (!secret) continue;

      try {
        const payload = parseCodexKeyringPayload(secret);
        const id = extractCodexIdentity(payload);
        const apiMode = isCodexApiKeyMode(payload);
        summaries.push({
          alias,
          email: id.email ?? (apiMode ? this.maskApiKey(payload.OPENAI_API_KEY) : undefined),
          planLabel: apiMode ? 'API Key' : id.planType ? formatCodexPlanName(id.planType) : undefined,
          authMode: payload.auth_mode ?? (apiMode ? 'apikey' : 'chatgpt'),
          isActive: active ? this.isMatching(active, payload) : false,
          isExpired: isCodexTokenExpired(payload, 60),
        });
      } catch {
        summaries.push({ alias, isActive: false, isExpired: true });
      }
    }

    return summaries.sort((a, b) => {
      if (a.isActive && !b.isActive) return -1;
      if (!a.isActive && b.isActive) return 1;
      return a.alias.localeCompare(b.alias);
    });
  }

  async getProfileQuota(alias: string, isActiveHint?: boolean): Promise<CodexQuotaSummary> {
    const cleanAlias = this.validateAlias(alias);
    const account = `${CODEX_PROFILE_PREFIX}${cleanAlias}`;
    const secret = await this.keychain.findGenericPassword(CODEX_KEYCHAIN_SERVICE, account);
    if (!secret) {
      throw new ProfileNotFoundError(cleanAlias);
    }

    const payload = parseCodexKeyringPayload(secret);
    if (isCodexApiKeyMode(payload)) {
      return codexApiKeyQuota();
    }

    const activePayload = await this.readActivePayload();
    const isActive = isActiveHint ?? (activePayload ? this.isMatching(activePayload, payload) : false);
    const identity = extractCodexIdentity(payload);

    const usage = await fetchCodexUsage(payload, {
      ...this.fetchOptions,
      onPayloadRefreshed: async (refreshed) => {
        await this.keychain.addGenericPassword(
          CODEX_KEYCHAIN_SERVICE,
          account,
          encodeCodexKeyringPayload(refreshed),
          true
        );
        if (isActive) {
          await writeCodexAuthFileAtomic(refreshed, this.authFilePath);
        }
      },
    });

    return normalizeCodexQuota(usage, identity.planType);
  }

  async listProfilesWithQuota(): Promise<CodexProfileWithQuota[]> {
    const summaries = await this.listProfiles();
    return Promise.all(
      summaries.map(async (s): Promise<CodexProfileWithQuota> => {
        try {
          const quota = await this.getProfileQuota(s.alias, s.isActive);
          return {
            ...s,
            email: quota.email ?? s.email,
            planLabel: quota.planDisplayName,
            quota,
          };
        } catch (err) {
          return {
            ...s,
            quotaError: (err as Error).message,
          };
        }
      })
    );
  }

  async useProfile(alias: string): Promise<CodexProfileSummary> {
    const cleanAlias = this.validateAlias(alias);
    const account = `${CODEX_PROFILE_PREFIX}${cleanAlias}`;
    const secret = await this.keychain.findGenericPassword(CODEX_KEYCHAIN_SERVICE, account);
    if (!secret) {
      throw new ProfileNotFoundError(cleanAlias);
    }

    const payload = parseCodexKeyringPayload(secret);
    await writeCodexAuthFileAtomic(payload, this.authFilePath);

    const id = extractCodexIdentity(payload);
    const apiMode = isCodexApiKeyMode(payload);
    return {
      alias: cleanAlias,
      email: id.email ?? (apiMode ? this.maskApiKey(payload.OPENAI_API_KEY) : undefined),
      planLabel: apiMode ? 'API Key' : id.planType ? formatCodexPlanName(id.planType) : undefined,
      authMode: payload.auth_mode ?? (apiMode ? 'apikey' : 'chatgpt'),
      isActive: true,
      isExpired: isCodexTokenExpired(payload, 60),
    };
  }

  async deleteProfile(alias: string): Promise<boolean> {
    const cleanAlias = this.validateAlias(alias);
    return this.keychain.deleteGenericPassword(CODEX_KEYCHAIN_SERVICE, `${CODEX_PROFILE_PREFIX}${cleanAlias}`);
  }

  async getBestProfile(): Promise<CodexProfileWithQuota | null> {
    const entries = await this.listProfilesWithQuota();
    if (entries.length === 0) return null;

    const sorted = [...entries].sort((a, b) => {
      const sA = a.quota?.overallScore ?? 0;
      const sB = b.quota?.overallScore ?? 0;
      if (Math.abs(sA - sB) > 2.0) return sB - sA;

      const resetA = getCodexBottleneckResetMs(a.quota);
      const resetB = getCodexBottleneckResetMs(b.quota);
      if (resetA !== resetB) return resetA - resetB;

      if (a.isActive && !b.isActive) return -1;
      if (!a.isActive && b.isActive) return 1;
      return a.alias.localeCompare(b.alias);
    });

    return sorted[0] ?? null;
  }

  async useBestProfile(): Promise<{ profile: CodexProfileSummary; previousAlias?: string; score: number }> {
    const active = await this.getActiveSession();
    const best = await this.getBestProfile();
    if (!best) {
      throw new AgySwitcherError('No Codex profiles available to select');
    }
    const switched = await this.useProfile(best.alias);
    return {
      profile: switched,
      previousAlias: active?.matchedAlias,
      score: best.quota?.overallScore ?? 0,
    };
  }
}

function getCodexBottleneckResetMs(quota?: CodexQuotaSummary): number {
  if (!quota) return Number.MAX_SAFE_INTEGER;
  const primary = quota.primary5h ?? quota.spendLimit;
  const f5h = primary?.remainingFraction ?? 1;
  const fWeek = quota.secondaryWeekly?.remainingFraction ?? 1;
  if (f5h <= fWeek && primary?.resetTime) {
    const ms = Date.parse(primary.resetTime);
    if (!Number.isNaN(ms)) return ms;
  }
  if (quota.secondaryWeekly?.resetTime) {
    const ms = Date.parse(quota.secondaryWeekly.resetTime);
    if (!Number.isNaN(ms)) return ms;
  }
  if (primary?.resetTime) {
    const ms = Date.parse(primary.resetTime);
    if (!Number.isNaN(ms)) return ms;
  }
  return Number.MAX_SAFE_INTEGER;
}
