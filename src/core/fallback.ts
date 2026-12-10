import * as fs from 'node:fs/promises';
import * as path from 'node:path';
import * as os from 'node:os';
import * as crypto from 'node:crypto';
import type { AntigravityPayload } from './types.ts';

export function getDefaultFallbackFilePath(): string {
  return path.join(os.homedir(), '.gemini', 'jetski-standalone-oauth-token');
}

export function getDefaultCliTokenFilePath(): string {
  return path.join(os.homedir(), '.gemini', 'antigravity-cli', 'antigravity-oauth-token');
}

export const DEFAULT_FALLBACK_FILE_PATH = getDefaultFallbackFilePath();
export const DEFAULT_CLI_TOKEN_FILE_PATH = getDefaultCliTokenFilePath();

export function normalizeAntigravityPayload(payload: AntigravityPayload): AntigravityPayload {
  if (!payload.auth_method || payload.auth_method === 'oauth') {
    return {
      ...payload,
      auth_method: 'consumer',
    };
  }
  return { ...payload };
}

async function writeAtomicJsonFile(filePath: string, content: string): Promise<void> {
  const dir = path.dirname(filePath);
  await fs.mkdir(dir, { recursive: true });

  const timestamp = Date.now();
  const randomSuffix = crypto.randomBytes(6).toString('hex');
  const tempFileName = `.${path.basename(filePath)}.tmp.${timestamp}.${randomSuffix}`;
  const tempPath = path.join(dir, tempFileName);

  try {
    // Write file with mode 0o600 (-rw-------)
    await fs.writeFile(tempPath, content, { mode: 0o600, encoding: 'utf8' });
    // Explicitly chmod in case process umask masked out permissions
    await fs.chmod(tempPath, 0o600);
    // Atomically move temp file to target path
    await fs.rename(tempPath, filePath);
  } catch (error) {
    try {
      await fs.unlink(tempPath);
    } catch {
      // Ignore temp file cleanup error
    }
    throw error;
  }
}

async function unlinkIfExists(filePath: string): Promise<void> {
  try {
    await fs.unlink(filePath);
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== 'ENOENT') {
      throw error;
    }
  }
}

/**
 * Atomically writes normalized plain JSON to the fallback token file(s) with 0o600 permissions.
 * When `targetPath` is omitted, syncs both `~/.gemini/jetski-standalone-oauth-token` and
 * `~/.gemini/antigravity-cli/antigravity-oauth-token`. When an explicit `targetPath` is passed
 * without `cliTokenPath`, only `targetPath` is written (keeping tests isolated from `~/.gemini`).
 */
export async function syncFallbackFile(
  payload: AntigravityPayload,
  targetPath?: string,
  cliTokenPath?: string
): Promise<void> {
  const normalized = normalizeAntigravityPayload(payload);
  const jsonContent = JSON.stringify(normalized, null, 2);

  const primaryTarget = targetPath ?? getDefaultFallbackFilePath();
  await writeAtomicJsonFile(primaryTarget, jsonContent);

  const secondaryTarget =
    cliTokenPath !== undefined
      ? cliTokenPath
      : targetPath === undefined
        ? getDefaultCliTokenFilePath()
        : undefined;

  if (secondaryTarget && secondaryTarget !== primaryTarget) {
    await writeAtomicJsonFile(secondaryTarget, jsonContent);
  }
}

/**
 * Safely removes fallback token file(s) if they exist.
 * Symmetric with `syncFallbackFile`: isolates explicit `targetPath` unless `cliTokenPath` is given.
 */
export async function removeFallbackFile(
  targetPath?: string,
  cliTokenPath?: string
): Promise<void> {
  const primaryTarget = targetPath ?? getDefaultFallbackFilePath();
  await unlinkIfExists(primaryTarget);

  const secondaryTarget =
    cliTokenPath !== undefined
      ? cliTokenPath
      : targetPath === undefined
        ? getDefaultCliTokenFilePath()
        : undefined;

  if (secondaryTarget && secondaryTarget !== primaryTarget) {
    await unlinkIfExists(secondaryTarget);
  }
}
