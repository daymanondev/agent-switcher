import { describe, it, beforeEach, afterEach } from 'node:test';
import assert from 'node:assert/strict';
import * as crypto from 'node:crypto';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import {
  CREDENTIAL_BUNDLE_TEXT_PREFIX,
  CredentialBundleError,
  CredentialTransferService,
  InvalidPassphraseError,
  PassphraseRequiredError,
  decodeCredentialBundle,
  encodeCredentialBundle,
  inspectCredentialBundle,
} from '../../src/core/credential-bundle.ts';
import { FileProfileStore, type ProfileStoreProvider } from '../../src/core/profile-store.ts';
import { AgySwitcherError } from '../../src/core/errors.ts';

const ANTIGRAVITY_JSON = JSON.stringify({
  auth_method: 'consumer',
  id_token_email: 'agy@example.com',
  token: {
    access_token: 'ya29.agy-access',
    expires_in: 3599,
    expiry: '2026-12-30T12:00:00.000Z',
    refresh_token: '1//agy-refresh',
    token_type: 'Bearer',
  },
});

const CODEX_OAUTH_JSON = JSON.stringify({
  OPENAI_API_KEY: null,
  auth_mode: 'chatgpt',
  last_refresh: '2026-12-23T06:00:00.000Z',
  tokens: {
    access_token: 'eyJ.codex.access',
    account_id: 'acct-123',
    id_token:
      'eyJhbGciOiJub25lIn0.eyJlbWFpbCI6ImNvZGV4QGV4YW1wbGUuY29tIiwiaHR0cHM6Ly9hcGkub3BlbmFpLmNvbS9hdXRoIjp7ImNoYXRncHRfcGxhbl90eXBlIjoicHJvIn19.sig',
    refresh_token: 'rt_codex_123',
  },
});

const CODEX_APIKEY_JSON = JSON.stringify({
  OPENAI_API_KEY: 'sk-test-secret-key',
  auth_mode: 'apikey',
  last_refresh: null,
  tokens: null,
});

const CLAUDE_JSON = JSON.stringify({
  accountUuid: 'acct-claude',
  claudeAiOauth: {
    accessToken: 'sk-ant-oat01-test',
    expiresAt: 1796889999000,
    rateLimitTier: 'default_claude_max_20x',
    refreshToken: 'sk-ant-ort01-test',
    scopes: ['user:inference', 'user:profile'],
    subscriptionType: 'max',
  },
  displayName: 'Claude User',
  email: 'claude@example.com',
  organizationUuid: 'org-claude',
});

const GEMINI_JSON = JSON.stringify({
  access_token: 'ya29.gemini-access',
  email: 'gemini@example.com',
  expiry_date: 1796889999000,
  refresh_token: '1//gemini-refresh',
  scope: 'https://www.googleapis.com/auth/cloud-platform',
  token_type: 'Bearer',
});

describe('CredentialBundle Codec & Transfer Service', () => {
  let tmpDir: string;
  let store: FileProfileStore;

  beforeEach(async () => {
    tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-cred-bundle-test-'));
    store = new FileProfileStore(path.join(tmpDir, 'profiles'));
  });

  afterEach(async () => {
    await fs.rm(tmpDir, { recursive: true, force: true });
  });

  it('matches the shared cross-platform deterministic encrypted test vector', () => {
    const passphrase = 'cross-platform-secret-42';
    const salt = Buffer.from('000102030405060708090a0b0c0d0e0f', 'hex');
    const derived = crypto.pbkdf2Sync(Buffer.from(passphrase, 'utf8'), salt, 10_000, 32, 'sha256');
    assert.equal(
      derived.toString('hex'),
      '322ceb98daf18245dc65e705f835edd1195b302187e87cf488db761caa7af737'
    );

    const vectorEnvelope = JSON.stringify({
      alias: 'vector',
      cipher: {
        algorithm: 'aes-256-gcm',
        ciphertext:
          'vXaiXEvxdibgPJ7xCLBl87CaFP1pEiqfctCoac2d31OwtQosoEvTF5aHyOW54auxB8RSp44BAvkLA3GEZvPIAHoTjTImGHoF860zCEXKL4EZaliY+R79bHbk+OEx3f8S/p8m8Kn5KfHYT0h/bwjeF3qyJfqaptDDd1GOgm4W2NeZNNiKN43KyXnP8sMdjMYyxZ1tQo6K94eSCvSnQutbRegOPdkYNqQe',
        nonce: 'EBESExQVFhcYGRob',
        tag: 'QB5s7GLXPG5Tjn5cWNmb6w==',
      },
      encrypted: true,
      exportedAt: '2026-12-23T07:00:00.000Z',
      format: 'agent-switch-credential',
      kdf: {
        algorithm: 'pbkdf2-sha256',
        iterations: 10000,
        salt: 'AAECAwQFBgcICQoLDA0ODw==',
      },
      provider: 'antigravity',
      version: 1,
    });

    const decoded = decodeCredentialBundle(vectorEnvelope, passphrase);
    assert.equal(decoded.provider, 'antigravity');
    assert.equal(decoded.suggestedAlias, 'vector');
    assert.equal(decoded.email, 'vector@example.com');
    const parsed = JSON.parse(decoded.rawProfileJson);
    assert.equal(parsed.token.access_token, 'ya29.vector-access');
    assert.equal(parsed.token.refresh_token, '1//vector-refresh');

    // Tampering with provider breaks GCM AAD
    const tampered = vectorEnvelope.replace('"antigravity"', '"gemini"');
    assert.throws(() => decodeCredentialBundle(tampered, passphrase), InvalidPassphraseError);
  });

  it('round-trips all 4 providers (encrypted, plain, wrapped text, and raw fallback)', () => {
    const cases: Array<[ProfileStoreProvider, string, string, string | undefined]> = [
      ['antigravity', 'agy1', ANTIGRAVITY_JSON, 'agy@example.com'],
      ['codex', 'cdx1', CODEX_OAUTH_JSON, 'codex@example.com'],
      ['codex', 'cdxkey', CODEX_APIKEY_JSON, undefined],
      ['claude', 'cld1', CLAUDE_JSON, 'claude@example.com'],
      ['gemini', 'gem1', GEMINI_JSON, 'gemini@example.com'],
    ];

    for (const [provider, alias, json, expectedEmail] of cases) {
      const encrypted = encodeCredentialBundle({
        provider,
        alias,
        profileJson: json,
        passphrase: 'strong-password-123',
        iterations: 10_000,
      });

      assert.equal(encrypted.encrypted, true);
      assert.ok(encrypted.shareableText.startsWith(CREDENTIAL_BUNDLE_TEXT_PREFIX));
      assert.equal(encrypted.suggestedFilename, `${provider}-${alias}.agyswitch.json`);

      // Simulate chat line wrapping
      const wrapped = encrypted.shareableText.match(/.{1,36}/g)!.join('\n  ');
      const header = inspectCredentialBundle(`  ${wrapped}\n`);
      assert.equal(header.provider, provider);
      assert.equal(header.alias, alias);
      assert.equal(header.encrypted, true);
      assert.equal(header.isRawProfileFallback, false);

      const decodedEnc = decodeCredentialBundle(wrapped, 'strong-password-123');
      assert.equal(decodedEnc.provider, provider);
      assert.equal(decodedEnc.suggestedAlias, alias);
      assert.equal(decodedEnc.email, expectedEmail);

      // Plaintext envelope round-trip
      const plain = encodeCredentialBundle({
        provider,
        alias,
        profileJson: json,
      });
      assert.equal(plain.encrypted, false);
      const decodedPlain = decodeCredentialBundle(plain.jsonString);
      assert.equal(decodedPlain.provider, provider);
      assert.equal(decodedPlain.email, expectedEmail);

      if (provider === 'codex') {
        const parsed = JSON.parse(decodedPlain.rawProfileJson);
        if (alias === 'cdx1') {
          assert.equal(parsed.OPENAI_API_KEY, null);
        } else {
          assert.equal(parsed.tokens, null);
        }
      }

      // Raw provider profile fallback
      const rawHeader = inspectCredentialBundle(json);
      assert.equal(rawHeader.provider, provider);
      assert.equal(rawHeader.encrypted, false);
      assert.equal(rawHeader.isRawProfileFallback, true);
      const decodedRaw = decodeCredentialBundle(json);
      assert.equal(decodedRaw.provider, provider);
      assert.equal(decodedRaw.email, expectedEmail);
    }
  });

  it('validates error paths, tampered tags, and iteration bounds', () => {
    const encrypted = encodeCredentialBundle({
      provider: 'claude',
      alias: 'main',
      profileJson: CLAUDE_JSON,
      passphrase: 'secret',
      iterations: 10_000,
    });

    assert.throws(() => decodeCredentialBundle(encrypted.jsonString), PassphraseRequiredError);
    assert.throws(() => decodeCredentialBundle(encrypted.jsonString, 'wrong'), InvalidPassphraseError);

    const parsed = JSON.parse(encrypted.jsonString);
    const tagBuf = Buffer.from(parsed.cipher.tag, 'base64');
    tagBuf[0] ^= 0xff;
    parsed.cipher.tag = tagBuf.toString('base64');
    assert.throws(() => decodeCredentialBundle(JSON.stringify(parsed), 'secret'), InvalidPassphraseError);

    const lowIter = JSON.parse(encrypted.jsonString);
    lowIter.kdf.iterations = 100;
    assert.throws(() => decodeCredentialBundle(JSON.stringify(lowIter), 'secret'), CredentialBundleError);

    assert.throws(
      () => decodeCredentialBundle('{"hello":"world"}'),
      CredentialBundleError
    );
  });

  it('writes exported files with 0600 permissions and handles import conflicts', async () => {
    await store.writeProfile('codex', 'work', CODEX_OAUTH_JSON);
    const service = new CredentialTransferService({ profileStore: store });
    const outFile = path.join(tmpDir, 'work.agyswitch.json');

    const exported = await service.exportProfileToFile({
      provider: 'codex',
      alias: 'work',
      filePath: outFile,
      passphrase: 'file-password',
      iterations: 10_000,
    });
    assert.equal(exported.encrypted, true);

    const stat = await fs.stat(outFile);
    assert.equal(stat.mode & 0o777, 0o600);

    await assert.rejects(
      () => service.importCredentialFromFile({ filePath: outFile, passphrase: 'file-password' }),
      AgySwitcherError
    );

    await assert.rejects(
      () =>
        service.importCredentialFromFile({
          filePath: outFile,
          passphrase: 'file-password',
          aliasOverride: '../escape',
        }),
      AgySwitcherError
    );

    const imported = await service.importCredentialFromFile({
      filePath: outFile,
      passphrase: 'file-password',
      aliasOverride: 'work-imported',
    });
    assert.equal(imported.provider, 'codex');
    assert.equal(imported.alias, 'work-imported');
    assert.equal(imported.overwroteExisting, false);
    assert.equal(await store.hasProfile('codex', 'work-imported'), true);

    const overwritten = await service.importCredentialFromFile({
      filePath: outFile,
      passphrase: 'file-password',
      force: true,
    });
    assert.equal(overwritten.overwroteExisting, true);
  });
});
