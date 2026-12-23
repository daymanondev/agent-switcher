import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import { CredentialTransferService } from '../../src/core/credential-bundle.ts';
import { FileProfileStore } from '../../src/core/profile-store.ts';
import { runCli, parseCliArgs } from '../../src/cli/index.ts';

function makeIo(options?: { isTTY?: boolean; stdinText?: string; passwords?: string[] }) {
  let stdout = '';
  let stderr = '';
  const pwQueue = [...(options?.passwords ?? [])];
  return {
    io: {
      stdout: (text: string) => {
        stdout += text;
      },
      stderr: (text: string) => {
        stderr += text;
      },
      isTTY: options?.isTTY ?? false,
      readStdin: async () => options?.stdinText ?? '',
      promptPassword: async () => pwQueue.shift() ?? '',
    },
    getStdout: () => stdout,
    getStderr: () => stderr,
  };
}

const SAMPLE_AGY = JSON.stringify({
  auth_method: 'consumer',
  id_token_email: 'pro1@example.com',
  token: {
    access_token: 'ya29.pro1',
    refresh_token: '1//pro1',
    token_type: 'Bearer',
  },
});

const SAMPLE_CODEX = JSON.stringify({
  OPENAI_API_KEY: null,
  auth_mode: 'chatgpt',
  last_refresh: '2026-12-23T06:00:00.000Z',
  tokens: {
    access_token: 'eyJ.codex',
    account_id: 'acct-1',
    id_token:
      'eyJhbGciOiJub25lIn0.eyJlbWFpbCI6IndvcmtAZXhhbXBsZS5jb20ifQ.sig',
    refresh_token: 'rt_1',
  },
});

describe('CLI Export & Import Commands', () => {
  let tmpDir: string;
  let store: FileProfileStore;
  let transfer: CredentialTransferService;
  const origEnvPw = process.env.AGY_CREDENTIAL_PASSWORD;

  beforeEach(async () => {
    delete process.env.AGY_CREDENTIAL_PASSWORD;
    tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-cli-cred-test-'));
    store = new FileProfileStore(path.join(tmpDir, 'profiles'));
    transfer = new CredentialTransferService({ profileStore: store });
    await store.writeProfile('antigravity', 'pro1', SAMPLE_AGY);
    await store.writeProfile('codex', 'work', SAMPLE_CODEX);
  });

  afterEach(async () => {
    if (origEnvPw !== undefined) process.env.AGY_CREDENTIAL_PASSWORD = origEnvPw;
    else delete process.env.AGY_CREDENTIAL_PASSWORD;
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  it('parses export/import flags cleanly', () => {
    const parsed = parseCliArgs([
      'export',
      'pro1',
      '--provider=codex',
      '-o',
      '/tmp/out.json',
      '-p',
      'secret',
      '--json',
    ]);
    assert.equal(parsed.command, 'export');
    assert.deepEqual(parsed.positionals, ['pro1']);
    assert.equal(parsed.flags.provider, 'codex');
    assert.equal(parsed.flags.output, '/tmp/out.json');
    assert.equal(parsed.flags.password, 'secret');
    assert.equal(parsed.flags.json, true);
  });

  it('requires password or --plain in non-TTY export', async () => {
    const { io, getStderr } = makeIo({ isTTY: false });
    const code = await runCli(['export', 'pro1'], { io, credentialTransferService: transfer });
    assert.equal(code, 1);
    assert.match(getStderr(), /--password/);
    assert.match(getStderr(), /--plain/);
  });

  it('exports and imports encrypted agyswitch1: text via inline arg and stdin', async () => {
    const exp = makeIo({ isTTY: false });
    const expCode = await runCli(
      ['export', 'pro1', '-p', 'cli-secret'],
      { io: exp.io, credentialTransferService: transfer }
    );
    assert.equal(expCode, 0);
    const shareable = exp.getStdout().trim();
    assert.ok(shareable.startsWith('agyswitch1:'));
    assert.equal(exp.getStderr(), '');

    // Import inline text with --alias override
    const imp = makeIo({ isTTY: false });
    const impCode = await runCli(
      ['import', shareable, '--alias', 'pro1-copy', '-p', 'cli-secret'],
      { io: imp.io, credentialTransferService: transfer }
    );
    assert.equal(impCode, 0);
    assert.match(imp.getStdout(), /Imported antigravity profile 'pro1-copy' \(pro1@example\.com\)/);
    assert.equal(await store.hasProfile('antigravity', 'pro1-copy'), true);

    // Import from stdin with AGY_CREDENTIAL_PASSWORD and --force
    process.env.AGY_CREDENTIAL_PASSWORD = 'cli-secret';
    const impStdin = makeIo({ isTTY: false, stdinText: `${shareable}\n` });
    const stdinCode = await runCli(
      ['import', '-', '--force'],
      { io: impStdin.io, credentialTransferService: transfer }
    );
    assert.equal(stdinCode, 0);
    assert.match(impStdin.getStdout(), /\[overwritten\]/);
  });

  it('exports codex to 0600 file and sends warnings to stderr only', async () => {
    const outFile = path.join(tmpDir, 'codex-work.agyswitch.json');
    const expFile = makeIo({ isTTY: false });
    const code = await runCli(
      ['codex', 'export', 'work', '-o', outFile, '--plain'],
      { io: expFile.io, credentialTransferService: transfer }
    );
    assert.equal(code, 0);
    assert.match(expFile.getStdout(), /Exported codex profile 'work' \(unencrypted\)/);
    assert.match(expFile.getStderr(), /Warning: Exported unencrypted/);
    assert.match(expFile.getStderr(), /rotates refresh tokens/);

    const stat = await fs.stat(outFile);
    assert.equal(stat.mode & 0o777, 0o600);

    // Reject importing codex bundle as wrong provider
    const wrongProv = makeIo({ isTTY: false });
    const wrongCode = await runCli(
      ['import', outFile, '--provider', 'claude'],
      { io: wrongProv.io, credentialTransferService: transfer }
    );
    assert.equal(wrongCode, 1);
    assert.match(wrongProv.getStderr(), /provider mismatch/);

    // Import via `codex import` with --alias
    const impCodex = makeIo({ isTTY: false });
    const impCode = await runCli(
      ['codex', 'import', outFile, '--alias', 'work-clone'],
      { io: impCodex.io, credentialTransferService: transfer }
    );
    assert.equal(impCode, 0);
    assert.match(impCodex.getStdout(), /Imported codex profile 'work-clone' \(work@example\.com\)/);
    assert.equal(await store.hasProfile('codex', 'work-clone'), true);

    // Plain --json keeps stdout pure JSON and warnings on stderr
    const expJson = makeIo({ isTTY: false });
    const jsonCode = await runCli(
      ['codex', 'export', 'work', '--plain', '--json'],
      { io: expJson.io, credentialTransferService: transfer }
    );
    assert.equal(jsonCode, 0);
    const parsed = JSON.parse(expJson.getStdout());
    assert.equal(parsed.format, 'agent-switch-credential');
    assert.equal(parsed.provider, 'codex');
    assert.equal(parsed.encrypted, false);
    assert.match(expJson.getStderr(), /Warning:/);
  });

  it('supports interactive TTY passphrase prompts for export and import', async () => {
    const exp = makeIo({ isTTY: true, passwords: ['tty-pw', 'tty-pw'] });
    const expCode = await runCli(['export', 'pro1'], { io: exp.io, credentialTransferService: transfer });
    assert.equal(expCode, 0);
    const bundleText = exp.getStdout().trim();

    const imp = makeIo({ isTTY: true, passwords: ['tty-pw'] });
    const impCode = await runCli(
      ['import', bundleText, '--alias', 'from-tty'],
      { io: imp.io, credentialTransferService: transfer }
    );
    assert.equal(impCode, 0);
    assert.equal(await store.hasProfile('antigravity', 'from-tty'), true);
  });
});
