import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import {
  CODEX_KEYCHAIN_SERVICE,
  CODEX_PROFILE_PREFIX,
  CodexService,
  encodeCodexKeyringPayload,
  normalizeCodexQuota,
  parseCodexKeyringPayload,
  type CodexAuthPayload,
  type IKeychainService,
} from '../../src/core/index.ts';

class MemoryKeychain implements IKeychainService {
  private readonly items = new Map<string, string>();
  async findGenericPassword(service: string, account: string) {
    return this.items.get(`${service}:${account}`) ?? null;
  }
  async addGenericPassword(service: string, account: string, secret: string) {
    this.items.set(`${service}:${account}`, secret);
  }
  async deleteGenericPassword(service: string, account: string) {
    return this.items.delete(`${service}:${account}`);
  }
  async listAccounts(service: string, prefix = '') {
    const out: string[] = [];
    for (const k of this.items.keys()) {
      const idx = k.indexOf(':');
      if (k.slice(0, idx) === service && k.slice(idx + 1).startsWith(prefix)) {
        out.push(k.slice(idx + 1));
      }
    }
    return out;
  }
}

function makeJwt(claims: Record<string, unknown>): string {
  return `e30.${Buffer.from(JSON.stringify(claims)).toString('base64url')}.sig`;
}

describe('CodexService & Quota Normalizer', () => {
  let keychain: MemoryKeychain;
  let tmpDir: string;
  let authFilePath: string;

  beforeEach(async () => {
    keychain = new MemoryKeychain();
    tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-codex-test-'));
    authFilePath = path.join(tmpDir, 'auth.json');
  });

  afterEach(async () => {
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  it('normalizes Business spend_control quota cleanly', () => {
    const now = new Date('2026-12-10T10:00:00.000Z');
    const summary = normalizeCodexQuota(
      {
        plan_type: 'business',
        rate_limit: null,
        spend_control: {
          reached: false,
          individual_limit: {
            limit: '16000',
            remaining: '7264.5',
            remaining_percent: 45,
            reset_after_seconds: 86400,
          },
        },
      },
      'business',
      now
    );

    assert.equal(summary.planDisplayName, 'Business');
    assert.equal(summary.isPaidTier, true);
    assert.equal(summary.isUsable, true);
    assert.equal(summary.spendLimit?.percentage, 45);
    assert.equal(summary.spendLimit?.displayName, 'Spend Limit (7265/16000)');
    assert.equal(summary.overallScore, 50);
  });

  it('saves, switches, refreshes rotated tokens back to Keychain & auth.json, and picks best', async () => {
    const expiredAccess = makeJwt({ exp: Math.floor(Date.now() / 1000) - 300 });
    const freshAccess = makeJwt({ exp: Math.floor(Date.now() / 1000) + 3600 });
    const idToken1 = makeJwt({
      email: 'one@codex.test',
      'https://api.openai.com/auth': { chatgpt_plan_type: 'pro', chatgpt_account_id: 'acct_1' },
    });

    const payload1: CodexAuthPayload = {
      auth_mode: 'chatgpt',
      OPENAI_API_KEY: null,
      tokens: {
        id_token: idToken1,
        access_token: expiredAccess,
        refresh_token: 'rt_old_1',
        account_id: 'acct_1',
      },
      last_refresh: '2026-12-09T00:00:00.000Z',
    };

    await fs.writeFile(authFilePath, JSON.stringify(payload1), { mode: 0o600 });

    const service = new CodexService({
      keychain,
      authFilePath,
      fetchFn: async (input) => {
        const url = String(input);
        if (url.includes('/oauth/token')) {
          return new Response(
            JSON.stringify({
              access_token: freshAccess,
              refresh_token: 'rt_rotated_2',
            }),
            { status: 200 }
          );
        }
        return new Response(
          JSON.stringify({
            email: 'one@codex.test',
            plan_type: 'pro',
            rate_limit: {
              allowed: true,
              limit_reached: false,
              primary_window: { used_percent: 15, limit_window_seconds: 18000, reset_after_seconds: 3600 },
              secondary_window: { used_percent: 25, limit_window_seconds: 604800, reset_after_seconds: 86400 },
            },
          }),
          { status: 200 }
        );
      },
    });

    const saved = await service.saveProfile('primary');
    assert.equal(saved.email, 'one@codex.test');
    assert.equal(saved.planLabel, 'Pro');

    const enriched = await service.listProfilesWithQuota();
    assert.equal(enriched.length, 1);
    assert.equal(enriched[0]?.quota?.primary5h?.percentage, 85);

    const storedRaw = await keychain.findGenericPassword(
      CODEX_KEYCHAIN_SERVICE,
      `${CODEX_PROFILE_PREFIX}primary`
    );
    assert.ok(storedRaw);
    const stored = parseCodexKeyringPayload(storedRaw);
    assert.equal(stored.tokens?.refresh_token, 'rt_rotated_2');

    const disk = JSON.parse(await fs.readFile(authFilePath, 'utf8')) as CodexAuthPayload;
    assert.equal(disk.tokens?.refresh_token, 'rt_rotated_2');

    await service.saveApiKeyProfile('api', 'sk-test-codex-123456');
    await service.useProfile('api');
    const switched = JSON.parse(await fs.readFile(authFilePath, 'utf8')) as CodexAuthPayload;
    assert.equal(switched.auth_mode, 'apikey');
    assert.equal(switched.OPENAI_API_KEY, 'sk-test-codex-123456');

    const best = await service.useBestProfile();
    assert.equal(best.profile.alias, 'primary');
    assert.equal(encodeCodexKeyringPayload(payload1).startsWith('go-keyring-base64:'), true);
  });
});
