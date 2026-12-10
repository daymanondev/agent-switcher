import { spawn } from 'node:child_process';
import * as fsSync from 'node:fs';
import * as fs from 'node:fs/promises';
import * as os from 'node:os';
import * as path from 'node:path';
import { normalizeAntigravityPayload, syncFallbackFile } from './fallback.ts';
import type { AntigravityPayload } from './types.ts';

export interface AgyUsageBucket {
  id?: string;
  name?: string;
  description?: string;
  window?: string;
  remaining_fraction?: number;
  reset_time?: string;
  disabled?: boolean;
}

export interface AgyUsageGroup {
  name?: string;
  description?: string;
  buckets?: AgyUsageBucket[];
}

export interface AgyUsageCommandData {
  description?: string;
  groups?: AgyUsageGroup[];
}

export interface AgyUsageCommand {
  name?: string;
  data?: AgyUsageCommandData;
}

export interface AgyUsageOutput {
  status?: string;
  command?: AgyUsageCommand;
}

export interface AgyUsageRunnerOptions {
  agyBinaryPath?: string;
  timeoutMs?: number;
  env?: NodeJS.ProcessEnv;
}

export interface IAgyUsageRunner {
  fetchUsage(
    payload: AntigravityPayload,
    options?: AgyUsageRunnerOptions
  ): Promise<AgyUsageCommandData | null>;
}

const ALLOWED_ENV_KEYS = [
  'PATH',
  'USER',
  'LOGNAME',
  'SHELL',
  'LANG',
  'LC_ALL',
  'TMPDIR',
] as const;

const DEFAULT_TIMEOUT_MS = 30_000;

function isExistingFile(filePath: string): boolean {
  try {
    return fsSync.existsSync(filePath) && fsSync.statSync(filePath).isFile();
  } catch {
    return false;
  }
}

export function findAgyBinaryPath(
  explicitPath?: string,
  baseEnv: NodeJS.ProcessEnv = process.env,
  fallbackPaths: string[] = [
    path.join(os.homedir(), '.local', 'bin', 'agy'),
    '/opt/homebrew/bin/agy',
    '/usr/local/bin/agy',
    '/usr/bin/agy',
  ]
): string | null {
  if (explicitPath && isExistingFile(explicitPath)) {
    return explicitPath;
  }

  const envBin = baseEnv.AGY_BIN;
  if (envBin && isExistingFile(envBin)) {
    return envBin;
  }

  const candidates: string[] = [];
  const pathEnv = baseEnv.PATH || '';
  for (const dir of pathEnv.split(path.delimiter)) {
    if (dir) {
      candidates.push(path.join(dir, 'agy'));
    }
  }

  candidates.push(...fallbackPaths);

  for (const candidate of candidates) {
    if (isExistingFile(candidate)) {
      return candidate;
    }
  }

  return null;
}

export function buildSanitizedEnv(
  baseEnv: NodeJS.ProcessEnv,
  tempHome: string
): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = {};
  for (const key of ALLOWED_ENV_KEYS) {
    const val = baseEnv[key];
    if (typeof val === 'string' && val.length > 0) {
      env[key] = val;
    }
  }
  env.HOME = tempHome;
  env.AGY_CLI_FORCE_FILE_TOKEN_STORAGE = '1';
  return env;
}

function runAgyUsageProcess(
  binPath: string,
  cwd: string,
  env: NodeJS.ProcessEnv,
  timeoutMs: number
): Promise<{ code: number | null; stdout: string; timedOut: boolean }> {
  return new Promise((resolve) => {
    let stdout = '';
    let settled = false;
    let timedOut = false;

    const child = spawn(binPath, ['usage', '--json'], {
      cwd,
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    const finish = (code: number | null) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({ code, stdout, timedOut });
    };

    const timer = setTimeout(() => {
      timedOut = true;
      try {
        child.kill('SIGTERM');
      } catch {
        // Ignore kill error
      }
      setTimeout(() => {
        try {
          if (!child.killed) {
            child.kill('SIGKILL');
          }
        } catch {
          // Ignore force kill error
        }
      }, 250).unref();
    }, timeoutMs);

    child.stdout?.setEncoding('utf8');
    child.stdout?.on('data', (chunk: string) => {
      stdout += chunk;
    });

    // Drain stderr so child never blocks on pipe buffer
    child.stderr?.resume();

    child.on('error', () => {
      finish(null);
    });

    child.on('close', (code) => {
      finish(code);
    });
  });
}

export class LocalAgyCLIUsageRunner implements IAgyUsageRunner {
  private readonly agyBinaryPath?: string;
  private readonly timeoutMs: number;
  private readonly baseEnv?: NodeJS.ProcessEnv;

  constructor(options?: AgyUsageRunnerOptions) {
    this.agyBinaryPath = options?.agyBinaryPath;
    this.timeoutMs = options?.timeoutMs ?? DEFAULT_TIMEOUT_MS;
    this.baseEnv = options?.env;
  }

  async fetchUsage(
    payload: AntigravityPayload,
    options?: AgyUsageRunnerOptions
  ): Promise<AgyUsageCommandData | null> {
    const baseEnv = options?.env ?? this.baseEnv ?? process.env;
    const binPath = findAgyBinaryPath(options?.agyBinaryPath ?? this.agyBinaryPath, baseEnv);
    if (!binPath) {
      return null;
    }

    const timeoutMs = options?.timeoutMs ?? this.timeoutMs;
    const tempHome = await fs.mkdtemp(path.join(os.tmpdir(), 'agy-usage-'));

    try {
      await fs.chmod(tempHome, 0o700);
      const geminiDir = path.join(tempHome, '.gemini');
      const fallbackTokenPath = path.join(geminiDir, 'jetski-standalone-oauth-token');
      const cliTokenPath = path.join(geminiDir, 'antigravity-cli', 'antigravity-oauth-token');

      const normalized = normalizeAntigravityPayload(payload);
      await syncFallbackFile(normalized, fallbackTokenPath, cliTokenPath);

      const childEnv = buildSanitizedEnv(baseEnv, tempHome);
      const result = await runAgyUsageProcess(binPath, tempHome, childEnv, timeoutMs);
      if (result.timedOut || result.code !== 0 || !result.stdout.trim()) {
        return null;
      }

      const parsed = JSON.parse(result.stdout) as AgyUsageOutput | null;
      if (!parsed || typeof parsed !== 'object') {
        return null;
      }
      if (parsed.status !== undefined && parsed.status !== 'SUCCESS') {
        return null;
      }

      const data = parsed.command?.data;
      if (!data || typeof data !== 'object') {
        return null;
      }

      return data;
    } catch {
      return null;
    } finally {
      await fs.rm(tempHome, { recursive: true, force: true }).catch(() => {});
    }
  }
}
