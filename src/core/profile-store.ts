import * as crypto from 'node:crypto';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import { AgySwitcherError } from './errors.ts';

export type ProfileStoreProvider = 'antigravity' | 'codex' | 'claude' | 'gemini';

const ALIAS_REGEX = /^[a-zA-Z0-9_-]+$/;

export interface IProfileStore {
  getBaseDir(): string;
  getProviderDir(provider: ProfileStoreProvider): string;
  getProfilePath(provider: ProfileStoreProvider, alias: string): string;
  hasProfile(provider: ProfileStoreProvider, alias: string): Promise<boolean>;
  readProfile(provider: ProfileStoreProvider, alias: string): Promise<string | null>;
  writeProfile(provider: ProfileStoreProvider, alias: string, content: string): Promise<void>;
  deleteProfile(provider: ProfileStoreProvider, alias: string): Promise<boolean>;
  listProfileAliases(provider: ProfileStoreProvider): Promise<string[]>;
}

/**
 * Resolves the root folder where saved account profiles are stored.
 * Precedence: AGY_PROFILES_DIR -> $XDG_CONFIG_HOME/agy-switcher/profiles -> ~/.config/agy-switcher/profiles.
 */
export function getDefaultProfilesDir(): string {
  const override = process.env.AGY_PROFILES_DIR?.trim();
  if (override) {
    return path.resolve(override);
  }
  const xdgConfig = process.env.XDG_CONFIG_HOME?.trim();
  const configRoot = xdgConfig || path.join(os.homedir(), '.config');
  return path.join(configRoot, 'agy-switcher', 'profiles');
}

/**
 * Validates and trims a profile alias so it is safe to use as a filename.
 */
export function validateProfileAlias(alias: string): string {
  if (!alias || typeof alias !== 'string' || !alias.trim()) {
    throw new AgySwitcherError('Profile alias cannot be empty');
  }
  const clean = alias.trim();
  if (!ALIAS_REGEX.test(clean)) {
    throw new AgySwitcherError(
      `Invalid profile alias "${clean}". Only alphanumeric characters, dashes, and underscores are allowed.`
    );
  }
  return clean;
}

/**
 * Formats a profile payload as pretty-printed UTF-8 JSON with a trailing newline.
 */
export function formatProfileJson(payload: unknown): string {
  return `${JSON.stringify(payload, null, 2)}\n`;
}

/**
 * Stores saved account profiles as atomic 0600 JSON files under:
 * `<baseDir>/<provider>/<alias>.json`
 */
export class FileProfileStore implements IProfileStore {
  private readonly baseDir: string;

  constructor(baseDir?: string) {
    this.baseDir = baseDir ? path.resolve(baseDir) : getDefaultProfilesDir();
  }

  getBaseDir(): string {
    return this.baseDir;
  }

  getProviderDir(provider: ProfileStoreProvider): string {
    return path.join(this.baseDir, provider);
  }

  getProfilePath(provider: ProfileStoreProvider, alias: string): string {
    const cleanAlias = validateProfileAlias(alias);
    return path.join(this.getProviderDir(provider), `${cleanAlias}.json`);
  }

  async hasProfile(provider: ProfileStoreProvider, alias: string): Promise<boolean> {
    const filePath = this.getProfilePath(provider, alias);
    try {
      const stat = await fs.stat(filePath);
      return stat.isFile();
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        return false;
      }
      throw error;
    }
  }

  async readProfile(provider: ProfileStoreProvider, alias: string): Promise<string | null> {
    const filePath = this.getProfilePath(provider, alias);
    try {
      return await fs.readFile(filePath, 'utf8');
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        return null;
      }
      throw error;
    }
  }

  async writeProfile(provider: ProfileStoreProvider, alias: string, content: string): Promise<void> {
    const cleanAlias = validateProfileAlias(alias);
    const providerDir = this.getProviderDir(provider);
    const targetPath = path.join(providerDir, `${cleanAlias}.json`);

    await fs.mkdir(this.baseDir, { recursive: true, mode: 0o700 });
    await fs.chmod(this.baseDir, 0o700);
    await fs.mkdir(providerDir, { recursive: true, mode: 0o700 });
    await fs.chmod(providerDir, 0o700);

    const tempName = `.${cleanAlias}.json.tmp.${Date.now()}.${crypto.randomBytes(6).toString('hex')}`;
    const tempPath = path.join(providerDir, tempName);

    try {
      await fs.writeFile(tempPath, content, { mode: 0o600, encoding: 'utf8' });
      await fs.chmod(tempPath, 0o600);
      await fs.rename(tempPath, targetPath);
    } catch (error) {
      await fs.unlink(tempPath).catch(() => {});
      throw error;
    }
  }

  async deleteProfile(provider: ProfileStoreProvider, alias: string): Promise<boolean> {
    const filePath = this.getProfilePath(provider, alias);
    try {
      await fs.unlink(filePath);
      return true;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        return false;
      }
      throw error;
    }
  }

  async listProfileAliases(provider: ProfileStoreProvider): Promise<string[]> {
    const providerDir = this.getProviderDir(provider);
    let entries: string[];
    try {
      entries = await fs.readdir(providerDir);
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === 'ENOENT') {
        return [];
      }
      throw error;
    }

    const aliases: string[] = [];
    for (const entry of entries) {
      if (entry.startsWith('.') || !entry.endsWith('.json')) {
        continue;
      }
      const alias = entry.slice(0, -'.json'.length);
      if (!ALIAS_REGEX.test(alias)) {
        continue;
      }
      aliases.push(alias);
    }

    return aliases.sort();
  }
}
