import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { runCli } from '../../src/cli/commands.ts';
import { CodexService, type IKeychainService } from '../../src/core/index.ts';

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

describe('CLI `codex` subcommands', () => {
  let keychain: MemoryKeychain;
  let tmpDir: string;
  let authFilePath: string;
  let codexService: CodexService;

  beforeEach(async () => {
    keychain = new MemoryKeychain();
    tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-codex-cli-'));
    authFilePath = path.join(tmpDir, 'auth.json');
    const idToken = `e30.${Buffer.from(
      JSON.stringify({
        email: 'cli@codex.test',
        'https://api.openai.com/auth': { chatgpt_plan_type: 'plus', chatgpt_account_id: 'acct_cli' },
      })
    ).toString('base64url')}.sig`;
    const accessToken = `e30.${Buffer.from(
      JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 3600 })
    ).toString('base64url')}.sig`;

    await fs.writeFile(
      authFilePath,
      JSON.stringify({
        auth_mode: 'chatgpt',
        OPENAI_API_KEY: null,
        tokens: { id_token: idToken, access_token: accessToken, refresh_token: 'rt_cli', account_id: 'acct_cli' },
      })
    );

    codexService = new CodexService({
      keychain,
      authFilePath,
      fetchFn: async () =>
        new Response(
          JSON.stringify({
            email: 'cli@codex.test',
            plan_type: 'plus',
            rate_limit: {
              allowed: true,
              limit_reached: false,
              primary_window: { used_percent: 10, limit_window_seconds: 18000, reset_after_seconds: 3600 },
              secondary_window: { used_percent: 20, limit_window_seconds: 604800, reset_after_seconds: 86400 },
            },
          }),
          { status: 200 }
        ),
    });
  });

  afterEach(async () => {
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  const makeIo = (isTTY = false) => {
    let stdout = '';
    let stderr = '';
    return {
      io: {
        stdout: (s: string) => {
          stdout += s;
        },
        stderr: (s: string) => {
          stderr += s;
        },
        isTTY,
      },
      getStdout: () => stdout,
      getStderr: () => stderr,
    };
  };

  it('supports codex save, apikey, ls --json, status, use, best, and rm', async () => {
    const saveIo = makeIo();
    assert.equal(await runCli(['codex', 'save', 'work'], { codexService, io: saveIo.io }), 0);
    assert.match(saveIo.getStdout(), /Saved active Codex profile as 'work'/);

    const apiIo = makeIo();
    assert.equal(
      await runCli(['codex', 'apikey', 'backup', 'sk-test-key-999'], { codexService, io: apiIo.io }),
      0
    );

    const lsIo = makeIo();
    assert.equal(await runCli(['codex', 'ls', '--json'], { codexService, io: lsIo.io }), 0);
    const list = JSON.parse(lsIo.getStdout()) as Array<{ alias: string; quota?: { primary5h?: { percentage: number } } }>;
    assert.equal(list.length, 2);
    assert.equal(list.find((x) => x.alias === 'work')?.quota?.primary5h?.percentage, 90);

    const useIo = makeIo();
    assert.equal(await runCli(['codex', 'use', 'backup'], { codexService, io: useIo.io }), 0);

    const statusIo = makeIo();
    assert.equal(await runCli(['codex', 'status'], { codexService, io: statusIo.io }), 0);
    assert.match(statusIo.getStdout(), /Saved alias\s+: backup/);

    const bestIo = makeIo();
    assert.equal(await runCli(['codex', 'best'], { codexService, io: bestIo.io }), 0);
    assert.match(bestIo.getStdout(), /Selected 'work' as best Codex profile/);

    const rmIo = makeIo();
    assert.equal(await runCli(['codex', 'rm', 'backup'], { codexService, io: rmIo.io }), 0);
  });
});
