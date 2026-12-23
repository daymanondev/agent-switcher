import * as fs from 'node:fs/promises';
import * as path from 'node:path';
import { ProfileService } from '../core/profile.ts';
import { CloudCodeClient } from '../core/client.ts';
import { CodexService } from '../core/codex.ts';
import { rankProfiles } from '../core/scorer.ts';
import type { ProfileWithQuota } from '../core/types.ts';
import type { IAgyUsageRunner } from '../core/agy-cli-usage.ts';
import type { ProfileStoreProvider } from '../core/profile-store.ts';
import {
  CREDENTIAL_BUNDLE_TEXT_PREFIX,
  CredentialTransferService,
  isValidProvider,
} from '../core/credential-bundle.ts';
import {
  formatActiveStatus,
  formatCodexActiveStatus,
  formatCodexProfileTable,
  formatHelp,
  formatProfileTable,
  type ProfileListEntry,
} from './format.ts';
import { pickProfileInteractive, type PickerResult } from './picker.ts';

export const CLI_VERSION = '0.2.0';

export interface ParsedCliArgs {
  command?: string;
  positionals: string[];
  flags: {
    help: boolean;
    version: boolean;
    force: boolean;
    json: boolean;
    noQuota: boolean;
    dryRun: boolean;
    output?: string;
    password?: string;
    plain: boolean;
    provider?: string;
    alias?: string;
    text: boolean;
  };
}

export interface CliIo {
  stdout: (text: string) => void;
  stderr: (text: string) => void;
  isTTY: boolean;
  readStdin?: () => Promise<string>;
  promptPassword?: (prompt: string) => Promise<string>;
}

export interface CliDependencies {
  profileService?: ProfileService;
  codexService?: CodexService;
  credentialTransferService?: CredentialTransferService;
  client?: CloudCodeClient;
  usageRunner?: IAgyUsageRunner;
  io?: CliIo;
  picker?: (entries: ProfileListEntry[]) => Promise<PickerResult>;
}

/**
 * Parses CLI argv into command, positional arguments, and typed flags.
 */
export function parseCliArgs(argv: string[]): ParsedCliArgs {
  const positionals: string[] = [];
  const flags: ParsedCliArgs['flags'] = {
    help: false,
    version: false,
    force: false,
    json: false,
    noQuota: false,
    dryRun: false,
    plain: false,
    text: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '-h' || arg === '--help') flags.help = true;
    else if (arg === '-v' || arg === '--version') flags.version = true;
    else if (arg === '-f' || arg === '--force') flags.force = true;
    else if (arg === '--json') flags.json = true;
    else if (arg === '--no-quota') flags.noQuota = true;
    else if (arg === '--dry-run') flags.dryRun = true;
    else if (arg === '--plain' || arg === '--no-encrypt') flags.plain = true;
    else if (arg === '--text') flags.text = true;
    else if (arg === '-o' || arg === '--output') flags.output = argv[++i];
    else if (arg.startsWith('--output=')) flags.output = arg.slice('--output='.length);
    else if (arg === '-p' || arg === '--password' || arg === '--passphrase') flags.password = argv[++i];
    else if (arg.startsWith('--password=')) flags.password = arg.slice('--password='.length);
    else if (arg.startsWith('--passphrase=')) flags.password = arg.slice('--passphrase='.length);
    else if (arg === '--provider') flags.provider = argv[++i];
    else if (arg.startsWith('--provider=')) flags.provider = arg.slice('--provider='.length);
    else if (arg === '--alias') flags.alias = argv[++i];
    else if (arg.startsWith('--alias=')) flags.alias = arg.slice('--alias='.length);
    else positionals.push(arg);
  }

  const [command, ...rest] = positionals;
  return { command, positionals: rest, flags };
}

async function loadListEntries(
  service: ProfileService,
  options: { fetchQuota: boolean; client?: CloudCodeClient; usageRunner?: IAgyUsageRunner }
): Promise<ProfileListEntry[]> {
  const summaries = await service.listProfiles();
  if (!options.fetchQuota) {
    return summaries;
  }

  const fetchOne = async (summary: (typeof summaries)[number]): Promise<ProfileListEntry> => {
    try {
      const quota = await service.getProfileQuota(
        summary.alias,
        options.client,
        options.usageRunner ? { usageRunner: options.usageRunner } : undefined
      );
      return {
        ...summary,
        tier: quota.tierDisplayName,
        quota,
      };
    } catch (err) {
      return {
        ...summary,
        quotaError: (err as Error).message,
      };
    }
  };

  // A shared injected client mutates its active token per profile, so keep it sequential;
  // production calls create one isolated CloudCodeClient per profile and run in parallel.
  if (options.client) {
    const entries: ProfileListEntry[] = [];
    for (const summary of summaries) {
      entries.push(await fetchOne(summary));
    }
    return entries;
  }

  return Promise.all(summaries.map(fetchOne));
}

/**
 * Executes an `agy-switcher` CLI invocation and returns the process exit code.
 */
export async function runCli(argv: string[], deps?: CliDependencies): Promise<number> {
  const io: CliIo = deps?.io ?? {
    stdout: (text) => process.stdout.write(text),
    stderr: (text) => process.stderr.write(text),
    isTTY: Boolean(process.stdin.isTTY && process.stdout.isTTY),
  };

  const parsed = parseCliArgs(argv);

  if (parsed.flags.version) {
    io.stdout(`agy-switcher v${CLI_VERSION}\n`);
    return 0;
  }

  if (parsed.flags.help || (!parsed.command && !io.isTTY)) {
    io.stdout(formatHelp());
    return 0;
  }

  const service = deps?.profileService ?? new ProfileService();
  const client = deps?.client;
  const usageRunner = deps?.usageRunner;

  try {
    if (!parsed.command) {
      const entries = await loadListEntries(service, {
        fetchQuota: !parsed.flags.noQuota,
        client,
        usageRunner,
      });
      if (entries.length === 0) {
        io.stdout(formatProfileTable(entries));
        return 0;
      }

      const pick = deps?.picker ?? ((list) => pickProfileInteractive(list));
      const choice = await pick(entries);
      if (choice.action === 'cancel') {
        return 0;
      }
      if (choice.action === 'best') {
        return runBestCommand(service, client, usageRunner, false, io);
      }
      await service.useProfile(choice.alias);
      io.stdout(`Switched active profile to '${choice.alias}'\n`);
      return 0;
    }

    switch (parsed.command) {
      case 'codex':
        return runCodexCli(
          parsed.positionals,
          parsed.flags,
          deps?.codexService ?? new CodexService(),
          io,
          deps,
          deps?.picker
        );

      case 'export':
        return runExportCommand(parsed.positionals, parsed.flags, 'antigravity', io, deps);

      case 'import':
        return runImportCommand(parsed.positionals, parsed.flags, undefined, io, deps);

      case 'save': {
        const alias = parsed.positionals[0];
        if (!alias) {
          io.stderr('Error: missing required argument: alias\n');
          return 1;
        }
        try {
          const saved = await service.saveProfile(alias, { force: parsed.flags.force });
          const emailSuffix = saved.email ? ` (${saved.email})` : '';
          io.stdout(`Saved current profile as '${saved.alias}'${emailSuffix}\n`);
          return 0;
        } catch (err) {
          const msg = (err as Error).message;
          if (msg.includes('No active profile found')) {
            io.stderr('Error: No active Antigravity profile found to save\n');
            return 1;
          }
          throw err;
        }
      }

      case 'ls':
      case 'list': {
        const entries = await loadListEntries(service, {
          fetchQuota: !parsed.flags.noQuota,
          client,
          usageRunner,
        });
        if (parsed.flags.json) {
          io.stdout(`${JSON.stringify(entries, null, 2)}\n`);
        } else {
          io.stdout(formatProfileTable(entries));
        }
        return 0;
      }

      case 'use':
      case 'switch': {
        const alias = parsed.positionals[0];
        if (!alias) {
          io.stderr('Error: missing required argument: alias\n');
          return 1;
        }
        await service.useProfile(alias);
        io.stdout(`Switched active profile to '${alias}'\n`);
        return 0;
      }

      case 'best':
        return runBestCommand(service, client, usageRunner, parsed.flags.dryRun, io);

      case 'rm':
      case 'remove': {
        const alias = parsed.positionals[0];
        if (!alias) {
          io.stderr('Error: missing required argument: alias\n');
          return 1;
        }
        const deleted = await service.deleteProfile(alias);
        if (!deleted) {
          io.stderr(`Error: Profile '${alias}' not found\n`);
          return 1;
        }
        io.stdout(`Removed profile '${alias}'\n`);
        return 0;
      }

      case 'status': {
        const active = await service.getActiveProfile();
        if (!active) {
          io.stdout(formatActiveStatus(null));
          return 0;
        }
        const profiles = await service.listProfiles();
        const activeSummary = profiles.find((p) => p.isActive);
        let quota;
        if (activeSummary && !parsed.flags.noQuota) {
          quota = await service
            .getProfileQuota(
              activeSummary.alias,
              client,
              usageRunner ? { usageRunner } : undefined
            )
            .catch(() => undefined);
        }
        if (parsed.flags.json) {
          io.stdout(
            `${JSON.stringify({ email: active.email, alias: activeSummary?.alias, quota }, null, 2)}\n`
          );
        } else {
          io.stdout(formatActiveStatus(active, activeSummary?.alias, quota));
        }
        return 0;
      }

      default:
        io.stderr(`Error: unknown command '${parsed.command}'\n`);
        return 1;
    }
  } catch (err) {
    io.stderr(`Error: ${(err as Error).message}\n`);
    return 1;
  }
}

async function runBestCommand(
  service: ProfileService,
  client: CloudCodeClient | undefined,
  usageRunner: IAgyUsageRunner | undefined,
  dryRun: boolean,
  io: CliIo
): Promise<number> {
  const entries = await loadListEntries(service, { fetchQuota: true, client, usageRunner });
  if (entries.length === 0) {
    io.stderr('Error: No profiles configured\n');
    return 1;
  }

  const scorable: ProfileWithQuota[] = entries.map((e) => ({
    alias: e.alias,
    email: e.email,
    isActive: e.isActive,
    quota: e.quota,
  }));

  const ranked = rankProfiles(scorable);
  const top = ranked[0];
  if (!top) {
    io.stderr('Error: No profiles available to select\n');
    return 1;
  }

  if (dryRun) {
    io.stdout(`Selected '${top.alias}' as best profile (score: ${top.score.toFixed(1)}) [dry-run]\n`);
    return 0;
  }

  await service.useProfile(top.alias);
  io.stdout(
    `Selected '${top.alias}' as best profile (score: ${top.score.toFixed(1)})\n` +
      `Switched active profile to '${top.alias}'\n`
  );
  return 0;
}

async function defaultReadStdin(): Promise<string> {
  const chunks: Buffer[] = [];
  for await (const chunk of process.stdin) {
    chunks.push(typeof chunk === 'string' ? Buffer.from(chunk, 'utf8') : chunk);
  }
  return Buffer.concat(chunks).toString('utf8');
}

async function defaultPromptPassword(prompt: string): Promise<string> {
  return new Promise<string>((resolve, reject) => {
    const stdin = process.stdin;
    const stderr = process.stderr;
    stderr.write(prompt);
    const wasRaw = Boolean(stdin.isRaw);
    if (stdin.isTTY && typeof stdin.setRawMode === 'function') {
      stdin.setRawMode(true);
    }
    stdin.resume();
    stdin.setEncoding('utf8');

    let buffer = '';
    const cleanup = () => {
      stdin.removeListener('data', onData);
      if (stdin.isTTY && typeof stdin.setRawMode === 'function') {
        stdin.setRawMode(wasRaw);
      }
      stdin.pause();
    };

    const onData = (data: string) => {
      for (const ch of data) {
        if (ch === '\r' || ch === '\n' || ch === '\u0004') {
          cleanup();
          stderr.write('\n');
          resolve(buffer);
          return;
        }
        if (ch === '\u0003') {
          cleanup();
          stderr.write('\n');
          reject(new Error('Cancelled by user'));
          return;
        }
        if (ch === '\u007f' || ch === '\b') {
          if (buffer.length > 0) buffer = buffer.slice(0, -1);
          continue;
        }
        buffer += ch;
      }
    };

    stdin.on('data', onData);
  });
}

function resolveTransferService(
  deps: CliDependencies | undefined,
  providerHint?: ProfileStoreProvider
): CredentialTransferService {
  if (deps?.credentialTransferService) {
    return deps.credentialTransferService;
  }
  if (providerHint === 'codex' && deps?.codexService) {
    return new CredentialTransferService({ profileStore: deps.codexService.getProfileStore() });
  }
  if (deps?.profileService) {
    return new CredentialTransferService({ profileStore: deps.profileService.getProfileStore() });
  }
  if (deps?.codexService) {
    return new CredentialTransferService({ profileStore: deps.codexService.getProfileStore() });
  }
  return new CredentialTransferService();
}

async function runExportCommand(
  positionals: string[],
  flags: ParsedCliArgs['flags'],
  defaultProvider: ProfileStoreProvider,
  io: CliIo,
  deps?: CliDependencies
): Promise<number> {
  const alias = positionals[0];
  if (!alias) {
    io.stderr('Error: missing required argument: alias\n');
    return 1;
  }

  let provider: ProfileStoreProvider = defaultProvider;
  if (flags.provider !== undefined) {
    if (!isValidProvider(flags.provider)) {
      io.stderr(
        `Error: invalid provider '${flags.provider}'. Expected one of: antigravity, codex, claude, gemini\n`
      );
      return 1;
    }
    provider = flags.provider;
  }

  let passphrase: string | undefined;
  if (flags.password !== undefined) {
    if (flags.password.length === 0) {
      io.stderr('Error: passphrase cannot be empty. Use --plain for unencrypted export.\n');
      return 1;
    }
    passphrase = flags.password;
  } else if (process.env.AGY_CREDENTIAL_PASSWORD) {
    passphrase = process.env.AGY_CREDENTIAL_PASSWORD;
  } else if (flags.plain) {
    passphrase = undefined;
  } else if (io.isTTY) {
    const promptFn = io.promptPassword ?? defaultPromptPassword;
    const entered = await promptFn('Passphrase (leave empty for unencrypted): ');
    if (entered.length > 0) {
      const confirm = await promptFn('Confirm passphrase: ');
      if (entered !== confirm) {
        io.stderr('Error: passphrases do not match\n');
        return 1;
      }
      passphrase = entered;
    }
  } else {
    io.stderr(
      'Error: non-interactive export requires --password <passphrase>, AGY_CREDENTIAL_PASSWORD, or --plain\n'
    );
    return 1;
  }

  const transfer = resolveTransferService(deps, provider);

  if (flags.output) {
    const result = await transfer.exportProfileToFile({
      provider,
      alias,
      filePath: flags.output,
      passphrase,
    });
    const modeLabel = result.encrypted ? 'encrypted' : 'unencrypted';
    io.stdout(
      `Exported ${provider} profile '${result.alias}' (${modeLabel}) to ${flags.output}\n`
    );
    if (!result.encrypted) {
      io.stderr(
        'Warning: Exported unencrypted credential containing raw tokens/API keys. Keep this file private.\n'
      );
    }
    if (provider === 'codex' || provider === 'claude') {
      io.stderr(
        `Note: ${provider} rotates refresh tokens. Using the same account on two machines concurrently may sign out the other.\n`
      );
    }
    return 0;
  }

  const result = await transfer.exportProfile({
    provider,
    alias,
    passphrase,
  });

  if (!result.encrypted) {
    io.stderr(
      'Warning: Exported unencrypted credential containing raw tokens/API keys. Keep it private.\n'
    );
  }
  if (provider === 'codex' || provider === 'claude') {
    io.stderr(
      `Note: ${provider} rotates refresh tokens. Using the same account on two machines concurrently may sign out the other.\n`
    );
  }

  if (flags.json) {
    io.stdout(result.jsonString);
  } else {
    io.stdout(`${result.shareableText}\n`);
  }
  return 0;
}

async function runImportCommand(
  positionals: string[],
  flags: ParsedCliArgs['flags'],
  forcedProvider: ProfileStoreProvider | undefined,
  io: CliIo,
  deps?: CliDependencies
): Promise<number> {
  const source = positionals[0];
  if (!source) {
    io.stderr('Error: missing required argument: file, bundle text, or -\n');
    return 1;
  }

  let expectedProvider = forcedProvider;
  if (!expectedProvider && flags.provider !== undefined) {
    if (!isValidProvider(flags.provider)) {
      io.stderr(
        `Error: invalid provider '${flags.provider}'. Expected one of: antigravity, codex, claude, gemini\n`
      );
      return 1;
    }
    expectedProvider = flags.provider;
  }

  let rawInput: string;
  let suggestedAliasFallback: string | undefined;
  const trimmedSource = source.trim();

  if (source === '-') {
    const readStdin = io.readStdin ?? defaultReadStdin;
    rawInput = await readStdin();
  } else if (
    trimmedSource.startsWith(CREDENTIAL_BUNDLE_TEXT_PREFIX) ||
    trimmedSource.startsWith('{')
  ) {
    rawInput = trimmedSource;
  } else {
    rawInput = await fs.readFile(source, 'utf8');
    suggestedAliasFallback = path.basename(source, path.extname(source));
  }

  const transfer = resolveTransferService(deps, expectedProvider);
  const header = transfer.inspectInput(rawInput);

  if (expectedProvider && header.provider !== expectedProvider) {
    io.stderr(
      `Error: bundle provider mismatch: expected '${expectedProvider}', got '${header.provider}'\n`
    );
    return 1;
  }

  let passphrase = flags.password ?? process.env.AGY_CREDENTIAL_PASSWORD;
  if (header.encrypted && !passphrase) {
    if (io.isTTY) {
      const promptFn = io.promptPassword ?? defaultPromptPassword;
      passphrase = await promptFn('Passphrase: ');
    } else {
      io.stderr(
        'Error: bundle is encrypted. Provide --password <passphrase> or set AGY_CREDENTIAL_PASSWORD.\n'
      );
      return 1;
    }
  }

  const imported = await transfer.importCredential({
    rawInput,
    passphrase,
    aliasOverride: flags.alias,
    force: flags.force,
    expectedProvider,
    suggestedAliasFallback,
  });

  const detail = imported.email ? ` (${imported.email})` : '';
  const suffix = imported.overwroteExisting ? ' [overwritten]' : '';
  io.stdout(`Imported ${imported.provider} profile '${imported.alias}'${detail}${suffix}\n`);
  return 0;
}

async function runCodexCli(
  positionals: string[],
  flags: ParsedCliArgs['flags'],
  codex: CodexService,
  io: CliIo,
  deps?: CliDependencies,
  customPicker?: (entries: ProfileListEntry[]) => Promise<PickerResult>
): Promise<number> {
  const [subcommand, ...rest] = positionals;

  if (!subcommand) {
    if (!io.isTTY) {
      const entries = flags.noQuota ? await codex.listProfiles() : await codex.listProfilesWithQuota();
      io.stdout(flags.json ? `${JSON.stringify(entries, null, 2)}\n` : formatCodexProfileTable(entries));
      return 0;
    }

    const entries = flags.noQuota ? await codex.listProfiles() : await codex.listProfilesWithQuota();
    if (entries.length === 0) {
      io.stdout(formatCodexProfileTable(entries));
      return 0;
    }
    const pickerEntries: ProfileListEntry[] = entries.map((e) => ({
      alias: e.alias,
      email: e.email,
      isActive: e.isActive,
      tier: e.planLabel,
      isExpired: e.isExpired,
      quotaError: 'quotaError' in e ? (e as { quotaError?: string }).quotaError : undefined,
    }));
    const pick = customPicker ?? ((list) => pickProfileInteractive(list));
    const choice = await pick(pickerEntries);
    if (choice.action === 'cancel') return 0;
    if (choice.action === 'best') {
      const res = await codex.useBestProfile();
      io.stdout(
        `Selected '${res.profile.alias}' as best Codex profile (score: ${res.score.toFixed(1)})\n` +
          `Switched active Codex profile to '${res.profile.alias}'\n`
      );
      return 0;
    }
    await codex.useProfile(choice.alias);
    io.stdout(`Switched active Codex profile to '${choice.alias}'\n`);
    return 0;
  }

  switch (subcommand) {
    case 'save': {
      const alias = rest[0];
      if (!alias) {
        io.stderr('Error: missing required argument: alias\n');
        return 1;
      }
      const saved = await codex.saveProfile(alias, { force: flags.force });
      const suffix = saved.email ? ` (${saved.email})` : '';
      io.stdout(`Saved active Codex profile as '${saved.alias}'${suffix}\n`);
      return 0;
    }

    case 'apikey': {
      const [alias, apiKey] = rest;
      if (!alias || !apiKey) {
        io.stderr('Error: usage: agy-switcher codex apikey <alias> <api-key>\n');
        return 1;
      }
      const saved = await codex.saveApiKeyProfile(alias, apiKey, { force: flags.force });
      io.stdout(`Saved Codex API key profile as '${saved.alias}'\n`);
      return 0;
    }

    case 'ls':
    case 'list': {
      const entries = flags.noQuota ? await codex.listProfiles() : await codex.listProfilesWithQuota();
      if (flags.json) {
        io.stdout(`${JSON.stringify(entries, null, 2)}\n`);
      } else {
        io.stdout(formatCodexProfileTable(entries));
      }
      return 0;
    }

    case 'use':
    case 'switch': {
      const alias = rest[0];
      if (!alias) {
        io.stderr('Error: missing required argument: alias\n');
        return 1;
      }
      await codex.useProfile(alias);
      io.stdout(`Switched active Codex profile to '${alias}'\n`);
      return 0;
    }

    case 'best': {
      const best = await codex.getBestProfile();
      if (!best) {
        io.stderr('Error: No Codex profiles available to select\n');
        return 1;
      }
      const score = best.quota?.overallScore ?? 0;
      if (flags.dryRun) {
        io.stdout(`Selected '${best.alias}' as best Codex profile (score: ${score.toFixed(1)}) [dry-run]\n`);
        return 0;
      }
      await codex.useProfile(best.alias);
      io.stdout(
        `Selected '${best.alias}' as best Codex profile (score: ${score.toFixed(1)})\n` +
          `Switched active Codex profile to '${best.alias}'\n`
      );
      return 0;
    }

    case 'rm':
    case 'remove': {
      const alias = rest[0];
      if (!alias) {
        io.stderr('Error: missing required argument: alias\n');
        return 1;
      }
      const deleted = await codex.deleteProfile(alias);
      if (!deleted) {
        io.stderr(`Error: Codex profile '${alias}' not found\n`);
        return 1;
      }
      io.stdout(`Removed Codex profile '${alias}'\n`);
      return 0;
    }

    case 'status': {
      const active = await codex.getActiveSession();
      if (!active) {
        io.stdout(formatCodexActiveStatus(null));
        return 0;
      }
      let quota;
      if (active.matchedAlias && !flags.noQuota) {
        quota = await codex.getProfileQuota(active.matchedAlias, true).catch(() => undefined);
      }
      if (flags.json) {
        io.stdout(`${JSON.stringify({ ...active, quota }, null, 2)}\n`);
      } else {
        io.stdout(formatCodexActiveStatus(active, quota));
      }
      return 0;
    }

    case 'export':
      return runExportCommand(rest, flags, 'codex', io, deps);

    case 'import':
      return runImportCommand(rest, flags, 'codex', io, deps);

    default:
      io.stderr(`Error: unknown codex command '${subcommand}'\n`);
      return 1;
  }
}
