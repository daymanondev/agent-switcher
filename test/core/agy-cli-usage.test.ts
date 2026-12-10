import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import * as fs from 'node:fs/promises';
import * as path from 'node:path';
import * as os from 'node:os';
import {
  findAgyBinaryPath,
  buildSanitizedEnv,
  LocalAgyCLIUsageRunner,
} from '../../src/core/agy-cli-usage.ts';
import type { AntigravityPayload } from '../../src/core/types.ts';

describe('Agy CLI Usage Runner (Unit Tests)', () => {
  let tempDir: string;

  const samplePayload: AntigravityPayload = {
    token: {
      access_token: 'ya29.cli-usage-token',
      token_type: 'Bearer',
      refresh_token: '1//cli-usage-refresh',
      expiry: '2026-12-10T18:00:00.000Z',
    },
    auth_method: 'oauth',
    id_token_email: 'cli-test@example.com',
  };

  beforeEach(async () => {
    tempDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-cli-usage-test-'));
  });

  afterEach(async () => {
    await fs.rm(tempDir, { recursive: true, force: true });
  });

  it('findAgyBinaryPath resolves explicit path, AGY_BIN, PATH, and returns null when missing', async () => {
    const binDir = path.join(tempDir, 'bin');
    await fs.mkdir(binDir, { recursive: true });
    const fakeAgy = path.join(binDir, 'agy');
    await fs.writeFile(fakeAgy, '#!/bin/sh\nexit 0\n', { mode: 0o755 });

    const explicit = findAgyBinaryPath(fakeAgy, {});
    assert.equal(explicit, fakeAgy);

    const viaEnv = findAgyBinaryPath(undefined, { AGY_BIN: fakeAgy });
    assert.equal(viaEnv, fakeAgy);

    const viaPath = findAgyBinaryPath(undefined, { PATH: binDir });
    assert.equal(viaPath, fakeAgy);

    const missing = findAgyBinaryPath(
      '/nonexistent/path/to/agy',
      {
        AGY_BIN: '/nonexistent/agy-env',
        PATH: tempDir,
      },
      []
    );
    assert.equal(missing, null);

    const missingWithFallback = findAgyBinaryPath(
      undefined,
      { PATH: tempDir },
      [path.join(tempDir, 'missing-agy')]
    );
    assert.equal(missingWithFallback, null);
  });

  it('buildSanitizedEnv retains only allowlist keys plus HOME and AGY_CLI_FORCE_FILE_TOKEN_STORAGE', () => {
    const env = buildSanitizedEnv(
      {
        PATH: '/usr/bin:/bin',
        USER: 'tester',
        LOGNAME: 'tester',
        SHELL: '/bin/zsh',
        LANG: 'en_US.UTF-8',
        LC_ALL: 'en_US.UTF-8',
        TMPDIR: '/tmp',
        HOME: '/Users/real-user',
        HTTPS_PROXY: 'http://127.0.0.1:9999',
        SSL_CERT_FILE: '/tmp/mitm.pem',
        ANTIGRAVITY_TOKEN: 'secret',
        AGY_EXTRA: 'leaked',
        JETSKI_FOO: 'leaked',
        GEMINI_API_KEY: 'leaked',
      },
      '/tmp/isolated-home'
    );

    assert.deepEqual(env, {
      PATH: '/usr/bin:/bin',
      USER: 'tester',
      LOGNAME: 'tester',
      SHELL: '/bin/zsh',
      LANG: 'en_US.UTF-8',
      LC_ALL: 'en_US.UTF-8',
      TMPDIR: '/tmp',
      HOME: '/tmp/isolated-home',
      AGY_CLI_FORCE_FILE_TOKEN_STORAGE: '1',
    });
  });

  it('fetchUsage isolates HOME (0o700), syncs both 0o600 normalized tokens, decodes JSON, and cleans up', async () => {
    const inspectPath = path.join(tempDir, 'inspected.json');
    const mockScript = path.join(tempDir, 'mock-agy.mjs');
    const scriptBody = [
      `#!${process.execPath}`,
      `import fs from 'node:fs';`,
      `import path from 'node:path';`,
      `const home = process.env.HOME;`,
      `const homeMode = fs.statSync(home).mode & 0o777;`,
      `const cliTokenPath = path.join(home, '.gemini', 'antigravity-cli', 'antigravity-oauth-token');`,
      `const fallbackPath = path.join(home, '.gemini', 'jetski-standalone-oauth-token');`,
      `const cliMode = fs.statSync(cliTokenPath).mode & 0o777;`,
      `const fallbackMode = fs.statSync(fallbackPath).mode & 0o777;`,
      `const cliJson = JSON.parse(fs.readFileSync(cliTokenPath, 'utf8'));`,
      `const fallbackJson = JSON.parse(fs.readFileSync(fallbackPath, 'utf8'));`,
      `fs.writeFileSync(${JSON.stringify(inspectPath)}, JSON.stringify({`,
      `  args: process.argv.slice(2),`,
      `  cwd: fs.realpathSync(process.cwd()),`,
      `  home: fs.realpathSync(home),`,
      `  homeMode,`,
      `  cliMode,`,
      `  fallbackMode,`,
      `  cliAuthMethod: cliJson.auth_method,`,
      `  fallbackAuthMethod: fallbackJson.auth_method,`,
      `  forceFileStorage: process.env.AGY_CLI_FORCE_FILE_TOKEN_STORAGE,`,
      `  leakedProxy: process.env.HTTPS_PROXY ?? null,`,
      `  leakedAgy: process.env.AGY_LEAK ?? null,`,
      `}));`,
      `process.stdout.write(JSON.stringify({`,
      `  status: 'SUCCESS',`,
      `  command: {`,
      `    name: 'usage',`,
      `    data: {`,
      `      groups: [`,
      `        {`,
      `          name: 'Gemini',`,
      `          buckets: [`,
      `            { id: 'gemini-5h', window: '5h', remaining_fraction: 0.9, reset_time: '2026-12-10T18:00:00Z', disabled: false },`,
      `            { id: 'gemini-weekly', window: 'weekly', remaining_fraction: 0.75, reset_time: '2026-12-17T00:00:00Z', disabled: false },`,
      `          ],`,
      `        },`,
      `      ],`,
      `    },`,
      `  },`,
      `}));`,
    ].join('\n');

    await fs.writeFile(mockScript, scriptBody, { mode: 0o755 });

    const runner = new LocalAgyCLIUsageRunner({
      agyBinaryPath: mockScript,
      env: {
        PATH: process.env.PATH,
        HTTPS_PROXY: 'http://bad-proxy',
        AGY_LEAK: 'should-be-stripped',
      },
    });

    const data = await runner.fetchUsage(samplePayload);
    assert.ok(data);
    assert.equal(data.groups?.length, 1);
    assert.equal(data.groups?.[0]?.buckets?.[0]?.id, 'gemini-5h');
    assert.equal(data.groups?.[0]?.buckets?.[1]?.id, 'gemini-weekly');

    const inspected = JSON.parse(await fs.readFile(inspectPath, 'utf8'));
    assert.deepEqual(inspected.args, ['usage', '--json']);
    assert.equal(inspected.cwd, inspected.home);
    assert.equal(inspected.homeMode, 0o700);
    assert.equal(inspected.cliMode, 0o600);
    assert.equal(inspected.fallbackMode, 0o600);
    assert.equal(inspected.cliAuthMethod, 'consumer');
    assert.equal(inspected.fallbackAuthMethod, 'consumer');
    assert.equal(inspected.forceFileStorage, '1');
    assert.equal(inspected.leakedProxy, null);
    assert.equal(inspected.leakedAgy, null);

    // Temp HOME must be cleaned up
    const tempHomeExists = await fs
      .access(inspected.home)
      .then(() => true)
      .catch(() => false);
    assert.equal(tempHomeExists, false);
  });

  it('fetchUsage returns null cleanly on non-zero exit, malformed JSON, error status, and timeout', async () => {
    const failScript = path.join(tempDir, 'fail-agy.mjs');
    await fs.writeFile(failScript, `#!${process.execPath}\nprocess.exit(1);\n`, { mode: 0o755 });
    const failRunner = new LocalAgyCLIUsageRunner({ agyBinaryPath: failScript });
    assert.equal(await failRunner.fetchUsage(samplePayload), null);

    const badJsonScript = path.join(tempDir, 'bad-json-agy.mjs');
    await fs.writeFile(badJsonScript, `#!${process.execPath}\nprocess.stdout.write('{not-json');\n`, {
      mode: 0o755,
    });
    const badJsonRunner = new LocalAgyCLIUsageRunner({ agyBinaryPath: badJsonScript });
    assert.equal(await badJsonRunner.fetchUsage(samplePayload), null);

    const errStatusScript = path.join(tempDir, 'err-status-agy.mjs');
    await fs.writeFile(
      errStatusScript,
      `#!${process.execPath}\nprocess.stdout.write(JSON.stringify({ status: 'ERROR', command: { data: { groups: [] } } }));\n`,
      { mode: 0o755 }
    );
    const errStatusRunner = new LocalAgyCLIUsageRunner({ agyBinaryPath: errStatusScript });
    assert.equal(await errStatusRunner.fetchUsage(samplePayload), null);

    const slowScript = path.join(tempDir, 'slow-agy.mjs');
    await fs.writeFile(
      slowScript,
      `#!${process.execPath}\nsetTimeout(() => process.exit(0), 5000);\n`,
      { mode: 0o755 }
    );
    const slowRunner = new LocalAgyCLIUsageRunner({ agyBinaryPath: slowScript, timeoutMs: 100 });
    assert.equal(await slowRunner.fetchUsage(samplePayload), null);
  });
});
