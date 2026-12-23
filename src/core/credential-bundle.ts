import * as crypto from 'node:crypto';
import * as fs from 'node:fs/promises';
import * as path from 'node:path';
import { AgySwitcherError, ProfileNotFoundError } from './errors.ts';
import { KEYRING_PREFIX } from './keychain.ts';
import {
  FileProfileStore,
  type IProfileStore,
  type ProfileStoreProvider,
  formatProfileJson,
  validateProfileAlias,
} from './profile-store.ts';

export const CREDENTIAL_BUNDLE_FORMAT = 'agent-switch-credential' as const;
export const CREDENTIAL_BUNDLE_VERSION = 1 as const;
export const CREDENTIAL_BUNDLE_TEXT_PREFIX = 'agyswitch1:';
export const CREDENTIAL_BUNDLE_KDF = 'pbkdf2-sha256' as const;
export const CREDENTIAL_BUNDLE_CIPHER = 'aes-256-gcm' as const;
export const DEFAULT_PBKDF2_ITERATIONS = 210_000;
export const MIN_PBKDF2_ITERATIONS = 10_000;
export const MAX_PBKDF2_ITERATIONS = 5_000_000;
export const CREDENTIAL_SALT_BYTES = 16;
export const CREDENTIAL_NONCE_BYTES = 12;
export const CREDENTIAL_TAG_BYTES = 16;
export const CREDENTIAL_KEY_BYTES = 32;

const VALID_PROVIDERS = new Set<ProfileStoreProvider>(['antigravity', 'codex', 'claude', 'gemini']);

export class CredentialBundleError extends AgySwitcherError {}

export class PassphraseRequiredError extends CredentialBundleError {
  constructor() {
    super('This credential bundle is encrypted. Enter its passphrase to import.');
  }
}

export class InvalidPassphraseError extends CredentialBundleError {
  constructor() {
    super('Incorrect passphrase or corrupted credential bundle.');
  }
}

export interface CredentialBundleHeader {
  provider: ProfileStoreProvider;
  alias?: string;
  exportedAt?: string;
  encrypted: boolean;
  isRawProfileFallback: boolean;
}

export interface DecodedCredentialBundle {
  provider: ProfileStoreProvider;
  suggestedAlias?: string;
  email?: string;
  authMode?: string;
  planLabel?: string;
  rawProfileJson: string;
}

export interface EncodeCredentialBundleOptions {
  provider: ProfileStoreProvider;
  alias: string;
  profileJson: string | Buffer;
  passphrase?: string;
  exportedAt?: Date;
  iterations?: number;
  saltOverride?: Buffer;
  nonceOverride?: Buffer;
}

export interface ExportedCredentialResult {
  provider: ProfileStoreProvider;
  alias: string;
  encrypted: boolean;
  jsonString: string;
  shareableText: string;
  suggestedFilename: string;
}

export interface ImportedCredentialResult {
  provider: ProfileStoreProvider;
  alias: string;
  email?: string;
  overwroteExisting: boolean;
}

interface ValidatedProfileMetadata {
  email?: string;
  authMode?: string;
  planLabel?: string;
  canonicalJson: string;
  object: Record<string, unknown>;
}

function aadBuffer(provider: ProfileStoreProvider): Buffer {
  return Buffer.from(`${CREDENTIAL_BUNDLE_FORMAT}:v${CREDENTIAL_BUNDLE_VERSION}:${provider}`, 'utf8');
}

function sortKeysDeep(value: unknown): unknown {
  if (Array.isArray(value)) {
    return value.map(sortKeysDeep);
  }
  if (value && typeof value === 'object') {
    const record = value as Record<string, unknown>;
    const sorted: Record<string, unknown> = {};
    for (const key of Object.keys(record).sort()) {
      sorted[key] = sortKeysDeep(record[key]);
    }
    return sorted;
  }
  return value;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === 'object' && !Array.isArray(value);
}

function isNonEmptyString(value: unknown): value is string {
  return typeof value === 'string' && value.trim().length > 0;
}

function decodeJwtClaims(jwt: unknown): Record<string, unknown> | null {
  if (typeof jwt !== 'string') return null;
  const parts = jwt.split('.');
  if (parts.length < 2) return null;
  try {
    const base64 = parts[1].replace(/-/g, '+').replace(/_/g, '/');
    const padded = base64 + '='.repeat((4 - (base64.length % 4)) % 4);
    const parsed = JSON.parse(Buffer.from(padded, 'base64').toString('utf8'));
    return isPlainObject(parsed) ? parsed : null;
  } catch {
    return null;
  }
}

export function isValidProvider(value: unknown): value is ProfileStoreProvider {
  return typeof value === 'string' && VALID_PROVIDERS.has(value as ProfileStoreProvider);
}

export function base64UrlEncode(buf: Buffer): string {
  return buf.toString('base64').replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/g, '');
}

export function base64UrlDecode(str: string): Buffer | null {
  const stripped = str.replace(/\s+/g, '');
  if (!stripped) return null;
  if (!/^[A-Za-z0-9\-_]+={0,2}$/.test(stripped)) return null;
  const normalized = stripped.replace(/-/g, '+').replace(/_/g, '/').replace(/=+$/g, '');
  const remainder = normalized.length % 4;
  if (remainder === 1) return null;
  const padded = remainder === 0 ? normalized : normalized + '='.repeat(4 - remainder);
  return Buffer.from(padded, 'base64');
}

function decodeStrictBase64(value: unknown, label: string): Buffer {
  if (typeof value !== 'string' || !value.trim()) {
    throw new CredentialBundleError(`Invalid ${label}.`);
  }
  const clean = value.replace(/\s+/g, '');
  if (!/^[A-Za-z0-9+/]*={0,2}$/.test(clean) || clean.length % 4 === 1) {
    throw new CredentialBundleError(`Invalid ${label} base64 encoding.`);
  }
  return Buffer.from(clean, 'base64');
}

function unwrapLegacyKeyringIfNeeded(input: string): string {
  const trimmed = input.trim();
  if (!trimmed.startsWith(KEYRING_PREFIX)) {
    return trimmed;
  }
  const base64Part = trimmed.slice(KEYRING_PREFIX.length);
  return Buffer.from(base64Part, 'base64').toString('utf8');
}

function extractEnvelopeJsonString(rawInput: string | Buffer): string {
  const raw = typeof rawInput === 'string' ? rawInput : rawInput.toString('utf8');
  const trimmed = raw.trim();
  if (!trimmed) {
    throw new CredentialBundleError('Credential input is empty.');
  }

  if (trimmed.startsWith(CREDENTIAL_BUNDLE_TEXT_PREFIX)) {
    const body = trimmed.slice(CREDENTIAL_BUNDLE_TEXT_PREFIX.length);
    const decoded = base64UrlDecode(body);
    if (!decoded) {
      throw new CredentialBundleError(`Invalid base64url text in ${CREDENTIAL_BUNDLE_TEXT_PREFIX} bundle.`);
    }
    return decoded.toString('utf8');
  }

  return unwrapLegacyKeyringIfNeeded(trimmed);
}

function parseJsonObject(jsonText: string): Record<string, unknown> {
  let parsed: unknown;
  try {
    parsed = JSON.parse(jsonText);
  } catch (err) {
    throw new CredentialBundleError(`Input is not valid JSON: ${(err as Error).message}`);
  }
  if (!isPlainObject(parsed)) {
    throw new CredentialBundleError('Expected a JSON object at top level.');
  }
  return parsed;
}

function isEnvelopeObject(obj: Record<string, unknown>): boolean {
  return obj.format === CREDENTIAL_BUNDLE_FORMAT;
}

function parseEnvelopeHeader(obj: Record<string, unknown>): CredentialBundleHeader {
  if (obj.format !== CREDENTIAL_BUNDLE_FORMAT) {
    throw new CredentialBundleError('Unsupported bundle format.');
  }
  if (typeof obj.version !== 'number' || !Number.isInteger(obj.version) || obj.version !== CREDENTIAL_BUNDLE_VERSION) {
    throw new CredentialBundleError(
      `Unsupported bundle version. Expected version ${CREDENTIAL_BUNDLE_VERSION}.`
    );
  }
  if (!isValidProvider(obj.provider)) {
    throw new CredentialBundleError('Unknown or missing provider in bundle.');
  }
  if (typeof obj.encrypted !== 'boolean') {
    throw new CredentialBundleError("Bundle is missing boolean 'encrypted' field.");
  }

  let alias: string | undefined;
  if (typeof obj.alias === 'string' && obj.alias.trim().length > 0) {
    alias = validateProfileAlias(obj.alias);
  }

  return {
    provider: obj.provider,
    alias,
    exportedAt: typeof obj.exportedAt === 'string' ? obj.exportedAt : undefined,
    encrypted: obj.encrypted,
    isRawProfileFallback: false,
  };
}

function detectRawProfileProvider(obj: Record<string, unknown>): ProfileStoreProvider {
  if (isPlainObject(obj.claudeAiOauth) && isNonEmptyString(obj.claudeAiOauth.accessToken)) {
    return 'claude';
  }

  if (
    isPlainObject(obj.token) &&
    isNonEmptyString(obj.token.access_token) &&
    isNonEmptyString(obj.token.refresh_token)
  ) {
    return 'antigravity';
  }

  const hasCodexSignals =
    isNonEmptyString(obj.OPENAI_API_KEY) ||
    typeof obj.auth_mode === 'string' ||
    (isPlainObject(obj.tokens) && isNonEmptyString(obj.tokens.access_token));
  if (hasCodexSignals && obj.claudeAiOauth === undefined && obj.token === undefined) {
    return 'codex';
  }

  if (
    isNonEmptyString(obj.access_token) &&
    obj.claudeAiOauth === undefined &&
    obj.token === undefined &&
    obj.tokens === undefined
  ) {
    return 'gemini';
  }

  throw new CredentialBundleError(
    'Unrecognized credential format. Expected an Agent Switch bundle or a valid provider profile JSON.'
  );
}

function validateAndExtract(
  provider: ProfileStoreProvider,
  obj: Record<string, unknown>
): ValidatedProfileMetadata {
  switch (provider) {
    case 'antigravity': {
      const token = obj.token;
      if (!isPlainObject(token) || !isNonEmptyString(token.access_token) || !isNonEmptyString(token.refresh_token)) {
        throw new CredentialBundleError('Antigravity payload is missing access_token or refresh_token.');
      }
      const sorted = sortKeysDeep(obj) as Record<string, unknown>;
      return {
        email: typeof obj.id_token_email === 'string' ? obj.id_token_email : undefined,
        authMode: typeof obj.auth_method === 'string' ? obj.auth_method : undefined,
        canonicalJson: formatProfileJson(sorted),
        object: sorted,
      };
    }

    case 'codex': {
      const hasApiKey = isNonEmptyString(obj.OPENAI_API_KEY);
      const tokens = obj.tokens;
      const hasAccessToken = isPlainObject(tokens) && isNonEmptyString(tokens.access_token);
      if (!hasApiKey && !hasAccessToken) {
        throw new CredentialBundleError('Codex payload must contain either OPENAI_API_KEY or tokens.access_token.');
      }
      const isApiKeyMode = hasApiKey && (!hasAccessToken || obj.auth_mode === 'apikey');

      const canonicalObj: Record<string, unknown> = {
        OPENAI_API_KEY: obj.OPENAI_API_KEY ?? null,
        auth_mode: obj.auth_mode ?? null,
        last_refresh: obj.last_refresh ?? null,
        tokens: isPlainObject(tokens) ? sortKeysDeep(tokens) : null,
      };

      const idClaims = isPlainObject(tokens) ? decodeJwtClaims(tokens.id_token) : null;
      const accessClaims = isPlainObject(tokens) ? decodeJwtClaims(tokens.access_token) : null;
      const email =
        (typeof idClaims?.email === 'string' ? idClaims.email : undefined) ??
        (typeof accessClaims?.email === 'string' ? accessClaims.email : undefined);
      const idAuth = isPlainObject(idClaims?.['https://api.openai.com/auth'])
        ? (idClaims['https://api.openai.com/auth'] as Record<string, unknown>)
        : null;
      const accessAuth = isPlainObject(accessClaims?.['https://api.openai.com/auth'])
        ? (accessClaims['https://api.openai.com/auth'] as Record<string, unknown>)
        : null;
      const planType =
        (typeof idAuth?.chatgpt_plan_type === 'string' ? idAuth.chatgpt_plan_type : undefined) ??
        (typeof accessAuth?.chatgpt_plan_type === 'string' ? accessAuth.chatgpt_plan_type : undefined);

      return {
        email,
        authMode: isApiKeyMode ? 'apikey' : (typeof obj.auth_mode === 'string' ? obj.auth_mode : 'chatgpt'),
        planLabel: isApiKeyMode ? 'API Key' : planType,
        canonicalJson: formatProfileJson(canonicalObj),
        object: canonicalObj,
      };
    }

    case 'claude': {
      const oauth = obj.claudeAiOauth;
      if (!isPlainObject(oauth) || !isNonEmptyString(oauth.accessToken)) {
        throw new CredentialBundleError('Claude payload is missing claudeAiOauth.accessToken.');
      }
      const sorted = sortKeysDeep(obj) as Record<string, unknown>;
      return {
        email: typeof obj.email === 'string' ? obj.email : undefined,
        authMode: 'oauth',
        planLabel: typeof oauth.subscriptionType === 'string' ? oauth.subscriptionType : undefined,
        canonicalJson: formatProfileJson(sorted),
        object: sorted,
      };
    }

    case 'gemini': {
      if (!isNonEmptyString(obj.access_token)) {
        throw new CredentialBundleError('Gemini CLI payload is missing access_token.');
      }
      const idClaims = decodeJwtClaims(obj.id_token);
      const email =
        (typeof obj.email === 'string' && obj.email.length > 0 ? obj.email : undefined) ??
        (typeof idClaims?.email === 'string' && idClaims.email.length > 0 ? idClaims.email : undefined);
      const sorted = sortKeysDeep(obj) as Record<string, unknown>;
      return {
        email,
        authMode: 'oauth',
        canonicalJson: formatProfileJson(sorted),
        object: sorted,
      };
    }
  }
}

export function sanitizeAliasFallback(raw?: string): string | undefined {
  if (!raw) return undefined;
  let s = raw.trim();
  if (!s) return undefined;
  if (s.endsWith('.agyswitch')) {
    s = s.slice(0, -'.agyswitch'.length);
  }
  s = s
    .replace(/[^a-zA-Z0-9_-]/g, '-')
    .replace(/-+/g, '-')
    .replace(/^[-_]+|[-_]+$/g, '');
  if (!s) return undefined;
  try {
    return validateProfileAlias(s);
  } catch {
    return undefined;
  }
}

export function encodeCredentialBundle(options: EncodeCredentialBundleOptions): ExportedCredentialResult {
  const cleanAlias = validateProfileAlias(options.alias);
  const rawString = typeof options.profileJson === 'string'
    ? options.profileJson
    : options.profileJson.toString('utf8');
  const unwrapped = unwrapLegacyKeyringIfNeeded(rawString);
  const parsedObj = parseJsonObject(unwrapped);
  const validated = validateAndExtract(options.provider, parsedObj);

  const exportedAt = (options.exportedAt ?? new Date()).toISOString();
  const isEncrypted = Boolean(options.passphrase && options.passphrase.length > 0);

  const envelope: Record<string, unknown> = {
    alias: cleanAlias,
    encrypted: isEncrypted,
    exportedAt,
    format: CREDENTIAL_BUNDLE_FORMAT,
    provider: options.provider,
    version: CREDENTIAL_BUNDLE_VERSION,
  };

  if (isEncrypted && options.passphrase) {
    const iterations = options.iterations ?? DEFAULT_PBKDF2_ITERATIONS;
    if (
      !Number.isInteger(iterations) ||
      iterations < MIN_PBKDF2_ITERATIONS ||
      iterations > MAX_PBKDF2_ITERATIONS
    ) {
      throw new CredentialBundleError(
        `PBKDF2 iteration count ${iterations} is outside allowed bounds (${MIN_PBKDF2_ITERATIONS}..${MAX_PBKDF2_ITERATIONS}).`
      );
    }

    const salt = options.saltOverride ?? crypto.randomBytes(CREDENTIAL_SALT_BYTES);
    const nonce = options.nonceOverride ?? crypto.randomBytes(CREDENTIAL_NONCE_BYTES);
    if (salt.length !== CREDENTIAL_SALT_BYTES) {
      throw new CredentialBundleError(`KDF salt must be ${CREDENTIAL_SALT_BYTES} bytes.`);
    }
    if (nonce.length !== CREDENTIAL_NONCE_BYTES) {
      throw new CredentialBundleError(`Cipher nonce must be ${CREDENTIAL_NONCE_BYTES} bytes.`);
    }

    const key = crypto.pbkdf2Sync(
      Buffer.from(options.passphrase, 'utf8'),
      salt,
      iterations,
      CREDENTIAL_KEY_BYTES,
      'sha256'
    );

    const cipher = crypto.createCipheriv('aes-256-gcm', key, nonce);
    cipher.setAAD(aadBuffer(options.provider));
    const plaintext = Buffer.from(validated.canonicalJson, 'utf8');
    const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const tag = cipher.getAuthTag();

    envelope.kdf = {
      algorithm: CREDENTIAL_BUNDLE_KDF,
      iterations,
      salt: salt.toString('base64'),
    };
    envelope.cipher = {
      algorithm: CREDENTIAL_BUNDLE_CIPHER,
      ciphertext: ciphertext.toString('base64'),
      nonce: nonce.toString('base64'),
      tag: tag.toString('base64'),
    };
  } else {
    envelope.payload = validated.object;
  }

  const sortedEnvelope = sortKeysDeep(envelope);
  const jsonString = formatProfileJson(sortedEnvelope);
  const compactJson = JSON.stringify(sortedEnvelope);
  const shareableText = `${CREDENTIAL_BUNDLE_TEXT_PREFIX}${base64UrlEncode(Buffer.from(compactJson, 'utf8'))}`;
  const suggestedFilename = `${options.provider}-${cleanAlias}.agyswitch.json`;

  return {
    provider: options.provider,
    alias: cleanAlias,
    encrypted: isEncrypted,
    jsonString,
    shareableText,
    suggestedFilename,
  };
}

export function inspectCredentialBundle(rawInput: string | Buffer): CredentialBundleHeader {
  const jsonString = extractEnvelopeJsonString(rawInput);
  const obj = parseJsonObject(jsonString);

  if (isEnvelopeObject(obj)) {
    return parseEnvelopeHeader(obj);
  }

  const provider = detectRawProfileProvider(obj);
  return {
    provider,
    encrypted: false,
    isRawProfileFallback: true,
  };
}

function decryptEnvelopePayload(
  obj: Record<string, unknown>,
  provider: ProfileStoreProvider,
  passphrase: string
): Record<string, unknown> {
  if (!isPlainObject(obj.kdf)) {
    throw new CredentialBundleError("Encrypted bundle is missing 'kdf' metadata.");
  }
  const kdf = obj.kdf;
  if (kdf.algorithm !== CREDENTIAL_BUNDLE_KDF) {
    throw new CredentialBundleError('Unsupported KDF algorithm.');
  }
  const iterations = kdf.iterations;
  if (
    typeof iterations !== 'number' ||
    !Number.isInteger(iterations) ||
    iterations < MIN_PBKDF2_ITERATIONS ||
    iterations > MAX_PBKDF2_ITERATIONS
  ) {
    throw new CredentialBundleError(
      `KDF iterations out of allowed range (${MIN_PBKDF2_ITERATIONS}..${MAX_PBKDF2_ITERATIONS}).`
    );
  }
  const salt = decodeStrictBase64(kdf.salt, 'KDF salt');
  if (salt.length !== CREDENTIAL_SALT_BYTES) {
    throw new CredentialBundleError('Invalid KDF salt length.');
  }

  if (!isPlainObject(obj.cipher)) {
    throw new CredentialBundleError("Encrypted bundle is missing 'cipher' metadata.");
  }
  const cipherMeta = obj.cipher;
  if (cipherMeta.algorithm !== CREDENTIAL_BUNDLE_CIPHER) {
    throw new CredentialBundleError('Unsupported cipher algorithm.');
  }
  const nonce = decodeStrictBase64(cipherMeta.nonce, 'cipher nonce');
  if (nonce.length !== CREDENTIAL_NONCE_BYTES) {
    throw new CredentialBundleError('Invalid cipher nonce length.');
  }
  const ciphertext = decodeStrictBase64(cipherMeta.ciphertext, 'ciphertext');
  const tag = decodeStrictBase64(cipherMeta.tag, 'authentication tag');
  if (tag.length !== CREDENTIAL_TAG_BYTES) {
    throw new CredentialBundleError('Invalid authentication tag length.');
  }

  const key = crypto.pbkdf2Sync(
    Buffer.from(passphrase, 'utf8'),
    salt,
    iterations,
    CREDENTIAL_KEY_BYTES,
    'sha256'
  );

  try {
    const decipher = crypto.createDecipheriv('aes-256-gcm', key, nonce);
    decipher.setAAD(aadBuffer(provider));
    decipher.setAuthTag(tag);
    const decrypted = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
    return parseJsonObject(decrypted.toString('utf8'));
  } catch {
    throw new InvalidPassphraseError();
  }
}

export function decodeCredentialBundle(
  rawInput: string | Buffer,
  passphrase?: string
): DecodedCredentialBundle {
  const jsonString = extractEnvelopeJsonString(rawInput);
  const obj = parseJsonObject(jsonString);

  if (isEnvelopeObject(obj)) {
    const header = parseEnvelopeHeader(obj);
    let payloadObj: Record<string, unknown>;

    if (header.encrypted) {
      if (!passphrase || passphrase.length === 0) {
        throw new PassphraseRequiredError();
      }
      payloadObj = decryptEnvelopePayload(obj, header.provider, passphrase);
    } else {
      if (!isPlainObject(obj.payload)) {
        throw new CredentialBundleError("Unencrypted bundle is missing a valid 'payload' object.");
      }
      payloadObj = obj.payload;
    }

    const validated = validateAndExtract(header.provider, payloadObj);
    return {
      provider: header.provider,
      suggestedAlias: header.alias,
      email: validated.email,
      authMode: validated.authMode,
      planLabel: validated.planLabel,
      rawProfileJson: validated.canonicalJson,
    };
  }

  const provider = detectRawProfileProvider(obj);
  const validated = validateAndExtract(provider, obj);
  return {
    provider,
    email: validated.email,
    authMode: validated.authMode,
    planLabel: validated.planLabel,
    rawProfileJson: validated.canonicalJson,
  };
}

async function writeFileAtomic0600(filePath: string, content: string): Promise<void> {
  const resolved = path.resolve(filePath);
  const dir = path.dirname(resolved);
  await fs.mkdir(dir, { recursive: true });
  const tempName = `.${path.basename(resolved)}.tmp.${Date.now()}.${crypto.randomBytes(6).toString('hex')}`;
  const tempPath = path.join(dir, tempName);

  try {
    await fs.writeFile(tempPath, content, { mode: 0o600, encoding: 'utf8' });
    await fs.chmod(tempPath, 0o600);
    await fs.rename(tempPath, resolved);
  } catch (err) {
    await fs.unlink(tempPath).catch(() => {});
    throw err;
  }
}

export class CredentialTransferService {
  private readonly profileStore: IProfileStore;

  constructor(options?: { profileStore?: IProfileStore; profilesDir?: string }) {
    this.profileStore = options?.profileStore ?? new FileProfileStore(options?.profilesDir);
  }

  getProfileStore(): IProfileStore {
    return this.profileStore;
  }

  async exportProfile(options: {
    provider: ProfileStoreProvider;
    alias: string;
    passphrase?: string;
    iterations?: number;
  }): Promise<ExportedCredentialResult> {
    const cleanAlias = validateProfileAlias(options.alias);
    const raw = await this.profileStore.readProfile(options.provider, cleanAlias);
    if (raw === null) {
      throw new ProfileNotFoundError(cleanAlias);
    }
    return encodeCredentialBundle({
      provider: options.provider,
      alias: cleanAlias,
      profileJson: raw,
      passphrase: options.passphrase,
      iterations: options.iterations,
    });
  }

  async exportProfileToFile(options: {
    provider: ProfileStoreProvider;
    alias: string;
    filePath: string;
    passphrase?: string;
    iterations?: number;
  }): Promise<ExportedCredentialResult> {
    const exported = await this.exportProfile(options);
    await writeFileAtomic0600(options.filePath, exported.jsonString);
    return exported;
  }

  inspectInput(rawInput: string | Buffer): CredentialBundleHeader {
    return inspectCredentialBundle(rawInput);
  }

  async inspectFile(filePath: string): Promise<CredentialBundleHeader> {
    const content = await fs.readFile(filePath, 'utf8');
    return inspectCredentialBundle(content);
  }

  async importCredential(options: {
    rawInput: string | Buffer;
    passphrase?: string;
    aliasOverride?: string;
    force?: boolean;
    expectedProvider?: ProfileStoreProvider;
    suggestedAliasFallback?: string;
  }): Promise<ImportedCredentialResult> {
    const decoded = decodeCredentialBundle(options.rawInput, options.passphrase);
    if (options.expectedProvider && decoded.provider !== options.expectedProvider) {
      throw new CredentialBundleError(
        `Bundle provider mismatch: expected '${options.expectedProvider}', got '${decoded.provider}'.`
      );
    }

    const override = options.aliasOverride?.trim();
    const rawAlias = override
      ? override
      : decoded.suggestedAlias ?? sanitizeAliasFallback(options.suggestedAliasFallback);
    if (!rawAlias) {
      throw new CredentialBundleError('Please provide a profile alias using --alias <name>.');
    }

    const cleanAlias = validateProfileAlias(rawAlias);
    const exists = await this.profileStore.hasProfile(decoded.provider, cleanAlias);
    if (exists && !options.force) {
      throw new AgySwitcherError(
        `Profile '${cleanAlias}' already exists for ${decoded.provider}. Pass --force to overwrite.`
      );
    }

    await this.profileStore.writeProfile(decoded.provider, cleanAlias, decoded.rawProfileJson);

    return {
      provider: decoded.provider,
      alias: cleanAlias,
      email: decoded.email,
      overwroteExisting: exists,
    };
  }

  async importCredentialFromFile(options: {
    filePath: string;
    passphrase?: string;
    aliasOverride?: string;
    force?: boolean;
    expectedProvider?: ProfileStoreProvider;
  }): Promise<ImportedCredentialResult> {
    const content = await fs.readFile(options.filePath, 'utf8');
    const stem = path.basename(options.filePath, path.extname(options.filePath));
    return this.importCredential({
      rawInput: content,
      passphrase: options.passphrase,
      aliasOverride: options.aliasOverride,
      force: options.force,
      expectedProvider: options.expectedProvider,
      suggestedAliasFallback: stem,
    });
  }
}
