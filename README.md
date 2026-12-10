# agy-switcher

Fast, Keychain-backed account switcher and quota monitor for **Google Antigravity CLI (`agy`)**, **OpenAI Codex CLI (`codex`)**, and **Paseo Desktop** on macOS.

Switch between multiple accounts in one click on the macOS Menu Bar (**Agent Switch**) or one command in your terminal (`agy-switcher` / `agys`)—without `/logout` or manual browser re-authentication—while tracking 5-hour and weekly quota windows with live local reset countdowns.

---

## Why `agy-switcher`?

`agy` stores only one active session in macOS Keychain (`service="gemini"`, `account="antigravity"`), and `codex` stores one active credential file (`~/.codex/auth.json`). Juggling multiple accounts normally forces repeated logouts and re-logins.

`agy-switcher` solves this cleanly across three interfaces:

- **Agent Switch (`macos/`):** Native Swift macOS 14+ Menu Bar app supporting both **Antigravity (`agy` CLI)** and **Codex (`codex` CLI)** with 1-click switching, `Switch Best`, `Save Active`, and native browser PKCE `Add Account`.
- **CLI (`agy-switcher` / `agys`):** Interactive TTY picker and `best` auto-selection for `agy`.
- **Paseo Desktop Plugin (`plugin/`):** Settings, Global Screen, Workspace Panel, and Command Center integration.
- **Zero plaintext refresh tokens in repo:** Saved profiles live inside **macOS Keychain** (`gemini:antigravity-profile:<alias>` and `codex-switcher:codex-profile:<alias>`), never inside this repository.
- **Zero hardcoded OAuth secrets in repo:** Auto-discovers installed-app Google OAuth client credentials from your local `agy` binary on first token refresh and caches them externally at `~/.config/agy-switcher/oauth.json` (`0600`).

---

## Agent Switch (macOS Menu Bar App)

`macos/` contains **Agent Switch**, a 100% native SwiftUI + AppKit Menu Bar app (`LSUIElement`, hidden from Dock) built on the shared 2-way Keychain contract ([docs/KEYCHAIN_CONTRACT.md](docs/KEYCHAIN_CONTRACT.md)):

- **CLI-only scope (safe alongside Desktop IDEs):** Switching in **Antigravity** updates `agy` CLI (`gemini:antigravity`, `~/.gemini/jetski-standalone-oauth-token`, `~/.gemini/antigravity-cli/antigravity-oauth-token`) without touching Antigravity Desktop's own session, so your Desktop app and Terminal CLI can stay on separate Google accounts. Switching in **Codex** updates `~/.codex/auth.json` (`0600`). Neither action kills running CLI or IDE processes.
- **Antigravity (`agy`) Quota:** Displays **Gemini (5h)** and **Gemini (Weekly)** windows via isolated `agy usage --json` (sanitized environment, zero mutation to Keychain or `~/.gemini`), with graceful Cloud Code HTTP fallback.
- **Codex (`codex`) Quota & API Keys:** Decodes `id_token` JWT (`email`, `plan`), queries 5-hour and 7-day rolling limits via OpenAI usage API, automatically persists rotated OAuth refresh tokens back to Keychain (and `~/.codex/auth.json` when active), and supports `OPENAI_API_KEY` profiles as a fallback tier.
- **On-demand refresh:** Refreshes quotas only when opening the Menu Bar popover or clicking **Refresh** (no background polling or automatic switching).
- **Onboarding & Utilities:** Both **Save Active** and **Add Account** (native loopback PKCE browser sign-in for both providers + API Key input for Codex), **Launch at Login**, customizable **Global Hotkey** (`⌘⇧A` default), and **Diagnostics**.

### Build & Run Agent Switch

```bash
# Run Swift unit tests (18 hermetic tests)
swift test --package-path macos

# Build Agent Switch.app and Agent-Switch.dmg
chmod +x macos/scripts/build-app.sh
./macos/scripts/build-app.sh --dmg

# Launch directly or install to /Applications
open "macos/dist/Agent Switch.app"
cp -R "macos/dist/Agent Switch.app" /Applications/
```

---

## Requirements

- **macOS 14+** (uses `/usr/bin/security` for Keychain operations)
- **Xcode / Swift 5.10+** (only needed to build **Agent Switch** from source)
- **Node.js >= 22.18** (native TypeScript execution for CLI & tests; tested on Node 24)
- **Antigravity CLI (`agy`)** installed locally *(and optionally **Codex CLI (`codex`)**)*
- *(Optional)* **Paseo Desktop >= 0.13.0** for the Paseo plugin

---

## CLI Installation

```bash
git clone https://github.com/daymanondev/agy-switcher.git
cd agy-switcher
npm install
npm link
```

This exposes both `agy-switcher` and the short alias `agys` on your `PATH`.

---

## CLI Quick Start (`agy`)

Save each Google account **once**:

```bash
# 1. With your first Google account already signed into `agy`:
agy-switcher save pro1

# 2. Inside `agy`, run /logout, sign into your second account via browser, then:
agy-switcher save pro2
```

After onboarding, switch between saved accounts without `/logout`:

```bash
agy-switcher ls       # Inspect all accounts, tiers, 5h & weekly quotas, and reset times
agy-switcher use pro2 # Switch active Keychain session & sync fallback files
agy-switcher best     # Automatically switch to the account with the highest available quota
agy-switcher          # Launch interactive TTY picker
```

---

## CLI Reference

| Command | Description |
| --- | --- |
| `agy-switcher` *(TTY)* | Open interactive picker (`↑/↓` or `j/k` move, `Enter` switch, `b` switch best, `q` quit) |
| `agy-switcher save <alias> [--force\|-f]` | Snapshot the active Keychain session under `<alias>` |
| `agy-switcher ls [--json] [--no-quota]` | List saved profiles with tier, Gemini, Claude/GPT 5h & Weekly quotas + reset times |
| `agy-switcher use <alias>` | Switch active Keychain slot (`gemini:antigravity`) and sync `~/.gemini/jetski-standalone-oauth-token` (`0600`) |
| `agy-switcher best [--dry-run]` | Score all profiles and switch to the one with the highest usable quota |
| `agy-switcher status [--json] [--no-quota]` | Show the currently active email, matched alias, and live quota breakdown |
| `agy-switcher rm <alias>` | Delete a saved profile from Keychain |
| `agy-switcher -h \| --help` | Show CLI help |
| `agy-switcher -v \| --version` | Show CLI version |

### Example `ls` Output

```text
ALIAS        EMAIL                    TIER            GEMINI               5H QUOTA             WEEKLY                    STATUS
----------------------------------------------------------------------------------------------------------------------------------
pro1         nick1@gmail.com          g1-pro-tier     [████░] 88% (3h 20m) [█████] 100% (ready) [███░░] 69% (6d 1h · 22/11 15:26) * active
pro2         nick2@gmail.com          g1-pro-tier     [█████] 100% (ready) [█████] 100% (ready) [█████] 100% (ready)          ready
```

### Best-Account Scoring

- **CLI / Paseo (`agy`):** `50%` Claude/GPT 5h + `30%` Claude/GPT Weekly + `20%` Gemini + `+5` paid-tier bonus, with a `0.10x` bottleneck gate when 5h `< 5%` and tie-breaking by earliest bottleneck reset time, then active profile.
- **Agent Switch (`Antigravity` tab):** `60%` Gemini 5h + `40%` Gemini Weekly + `+5` paid-tier bonus, with `0.10x` bottleneck gate when 5h or Weekly `< 5%`.
- **Agent Switch (`Codex` tab):** `60%` 5h + `40%` Weekly + `+5` paid-tier bonus (`Plus`/`Pro`/`Team`/`Enterprise`/`Business`), `0.10x` bottleneck gate when 5h `< 5%`, and `15.0` fallback score for `OPENAI_API_KEY` profiles.

---

## Paseo Desktop Plugin

The `plugin/` directory is a self-contained Paseo plugin (`>= 0.13.0`) built with `@getpaseo/plugin` and Hermes-compatible React Native primitives:

- **Settings Screen & Global Screen (`Antigravity Accounts`):** View all profiles with progress bars for Gemini (5h), Claude/GPT (5h), and Claude/GPT (Weekly) + local reset timestamps, save the current active session, remove profiles, or switch with 1 click.
- **Workspace Panel (`Antigravity`):** Quick switcher available in `workspace` and `explorer` locations.
- **Command Center Actions:**
  - `Antigravity: Open Account Switcher`
  - `Antigravity: Switch to Best Quota Account`

### Installing in Paseo

Install directly via Paseo's plugin manager using the Git repository URL:

```text
https://github.com/daymanondev/agy-switcher.git
```

Do not manually copy or hot-patch files into `~/.paseo/plugins/` while Paseo is running.

> **Session behavior:** Terminal `agy` and Paseo Desktop (`provider: "antigravity"`) share the same Keychain slot `gemini:antigravity`. Switching applies immediately to new `agy` sessions and newly spawned Paseo agents; already-running agent processes retain their in-memory tokens until restarted.

---

## How It Works & Security Model

Full specification: [docs/KEYCHAIN_CONTRACT.md](docs/KEYCHAIN_CONTRACT.md).

1. **Keychain Storage:** Uses macOS `/usr/bin/security` with `go-keyring-base64:<base64(JSON)>` payloads:
   - Antigravity active slot: `service="gemini"`, `account="antigravity"`
   - Antigravity saved slots: `service="gemini"`, `account="antigravity-profile:<alias>"`
   - Codex saved slots: `service="codex-switcher"`, `account="codex-profile:<alias>"`
2. **Atomic File Sync (`0600`):**
   - Antigravity switches write `~/.gemini/jetski-standalone-oauth-token` (and `~/.gemini/antigravity-cli/antigravity-oauth-token` in Agent Switch) via temp-file + `chmod 0600` + `rename`.
   - Codex switches write `~/.codex/auth.json` via temp-file + `chmod 0600` + `rename`.
3. **Token Refresh Safety:** Antigravity refreshes expired `access_token`s in memory only during read-only quota checks. Codex persists rotated OpenAI `refresh_token`s back to Keychain (and `~/.codex/auth.json` if active) so saved profiles stay valid.
4. **OAuth Client Discovery:** No OAuth `client_secret` or personal credentials are stored in this repository. Antigravity credentials are resolved in order:
   1. `AGY_OAUTH_CLIENT_ID` & `AGY_OAUTH_CLIENT_SECRET` env vars
   2. `~/.config/agy-switcher/oauth.json` (`0600`, outside the repo)
   3. Auto-extraction from the locally installed `agy` binary (`AGY_BIN` or `PATH` / `~/.local/bin/agy`)

### Environment Variables

| Variable | Purpose |
| --- | --- |
| `AGY_BIN` | Override path to the `agy` binary for OAuth client discovery & isolated usage checks |
| `AGY_OAUTH_CLIENT_ID` | Override Google OAuth client ID |
| `AGY_OAUTH_CLIENT_SECRET` | Override Google OAuth client secret |
| `AGY_SECURITY_BIN` | Override `/usr/bin/security` path (useful in tests) |
| `AGY_API_BASE_URL` | Override Cloud Code Assist base URL (default `https://daily-cloudcode-pa.googleapis.com`) |
| `AGY_USER_AGENT` | Override Cloud Code Assist `User-Agent` header |
| `AGY_TOKEN_URL` | Override Google OAuth2 token endpoint (default `https://oauth2.googleapis.com/token`) |
| `CODEX_OAUTH_CLIENT_ID` | Override OpenAI Codex OAuth client ID |
| `CODEX_TOKEN_URL` | Override OpenAI OAuth token endpoint |
| `CODEX_USAGE_URL` | Override Codex usage endpoint |

---

## Project Structure & Development

```text
agy-switcher/
├── bin/agy-switcher.mjs      # CLI executable entrypoint
├── docs/
│   └── KEYCHAIN_CONTRACT.md  # Shared 2-way Keychain & file storage specification
├── macos/                    # Native Swift macOS 14+ Menu Bar app ("Agent Switch")
│   ├── Package.swift
│   ├── Sources/
│   │   ├── AgentSwitchCore/  # Keychain, atomic sync, PKCE loopback OAuth, Antigravity & Codex providers
│   │   └── AgentSwitchApp/   # SwiftUI Menu Bar popover, Settings, Global Hotkey, Launch at Login
│   ├── Tests/
│   │   └── AgentSwitchCoreTests/
│   └── scripts/
│       └── build-app.sh      # Release .app + .dmg packager
├── src/
│   ├── core/                 # Keychain, fallback sync, OAuth refresh, Cloud Code client, quota normalizer, scorer
│   └── cli/                  # CLI parser, commands, quota table formatter, TTY picker
├── plugin/                   # Self-contained Paseo Desktop plugin
│   ├── paseo-plugin.json
│   ├── index.server.ts
│   ├── index.client.tsx
│   ├── shared/rpc.ts
│   ├── server/               # RPC handlers + synced core (`plugin/server/core/`)
│   └── client/               # Hermes-compatible React Native UI
├── scripts/
│   ├── sync-plugin-core.mjs  # Syncs src/core/ -> plugin/server/core/
│   └── check-bundle.mjs      # Verifies esbuild Hermes client + CJS server VM evaluation
└── test/                     # Unit tests (core, cli, plugin) + 4-tier hermetic E2E suite
```

### Verification Commands

```bash
# macOS Native App (Swift)
swift test --package-path macos
./macos/scripts/build-app.sh --dmg

# CLI & Paseo Plugin (Node/TypeScript)
npm run sync:plugin-core        # Sync src/core/ into plugin/server/core/
npm run sync:plugin-core:check  # Verify zero drift between src/core/ and plugin/server/core/
npm run typecheck               # Run tsc --noEmit
npm run check:bundle            # Build & validate Hermes client + CJS server bundles from git-tracked files
npm test                        # Run all unit, plugin, and 4-tier E2E tests (mocked Keychain & API)
npm run check                   # Run all Node/TS checks above
node test/run-e2e.mjs           # Print the 4-tier E2E summary matrix
```

---

## Disclaimer

`agy-switcher` and **Agent Switch** interact with macOS Keychain, `~/.codex/auth.json`, and internal endpoints used by the Google Antigravity CLI and OpenAI Codex CLI. Internal API payloads may change across CLI releases. This project is not affiliated with or endorsed by Google or OpenAI.
