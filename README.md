# agy-switcher

Fast, local folder-backed account switcher and quota monitor for **Google Antigravity CLI (`agy`)**, **OpenAI Codex CLI (`codex`)**, **Claude Code (`claude`)**, **Gemini CLI (`gemini`)**, and **Paseo Desktop** on macOS.

Switch between multiple accounts in one click on the macOS Menu Bar (**Agent Switch**) or one command in your terminal (`agy-switcher` / `agys`)—without `/logout` or manual browser re-authentication—while tracking 5-hour, weekly, spend-limit, and model-bucket quotas with live reset countdowns.

---

## Why `agy-switcher`?

AI coding CLIs each store only one active session on macOS (`gemini:antigravity`, `~/.codex/auth.json`, `Claude Code-credentials`, `~/.gemini/oauth_creds.json`). Juggling multiple personal, pro, team, or enterprise accounts normally forces repeated logouts and re-logins.

`agy-switcher` solves this cleanly across three interfaces:

- **Agent Switch (`macos/`):** Native Swift macOS 14+ Menu Bar app supporting **Antigravity (`agy`)**, **Codex (`codex`)**, **Claude Code (`claude`)**, and **Gemini CLI (`gemini`)** with 1-click switching, `Switch Best`, `Save Active`, and native browser PKCE `Add Account`.
- **CLI (`agy-switcher` / `agys`):** Interactive TTY picker, `best` auto-selection, and direct quota tables for both `agy` and `codex` (`agy-switcher codex ...`).
- **Paseo Desktop Plugin (`plugin/`):** Settings, Global Screen, Workspace Panel, and Command Center integration with an **Antigravity | Codex** switcher tab.
- **Zero plaintext refresh tokens in repo:** Saved profiles live outside this repository in `~/.config/agy-switcher/profiles/<provider>/<alias>.json` (`0600`).
- **Zero hardcoded OAuth secrets in repo:** Auto-discovers installed-app Google OAuth client credentials from your local `agy` or `gemini` CLI installation on first token refresh and caches them externally under `~/.config/agy-switcher/` (`0600`).

---

## Agent Switch (macOS Menu Bar App)

`macos/` contains **Agent Switch**, a 100% native SwiftUI + AppKit Menu Bar app (`LSUIElement`, hidden from Dock) built on the shared folder & CLI storage contract ([docs/KEYCHAIN_CONTRACT.md](docs/KEYCHAIN_CONTRACT.md)):

| Provider Tab | Local Target Updated on Switch | Live Quota Source | Onboarding Methods |
| --- | --- | --- | --- |
| **Antigravity** (`agy`) | `gemini:antigravity` Keychain + `~/.gemini/jetski-standalone-oauth-token` + `~/.gemini/antigravity-cli/antigravity-oauth-token` (CLI-only; Desktop IDE stays separate) | Gemini **5h** & **Weekly** via isolated `agy usage --json` (or Cloud Code HTTP fallback) | `Save Active`, Browser PKCE OAuth |
| **Codex** (`codex`) | `~/.codex/auth.json` (`0600`) | **5h**, **Weekly**, **Spend Limit** (Business/Enterprise), or **Unlimited Credits** via `chatgpt.com/backend-api/wham/usage` | `Save Active`, Browser PKCE OAuth, `OPENAI_API_KEY` |
| **Claude** (`claude`) | `Claude Code-credentials` Keychain (`claudeAiOauth` updated, preserving `mcpOAuth`) | **5h**, **Weekly**, & **Sonnet/Opus Weekly** via `api.anthropic.com/api/oauth/usage` | `Save Active`, Browser PKCE OAuth |
| **Gemini CLI** (`gemini`) | `~/.gemini/oauth_creds.json` + `~/.gemini/google_accounts.json` (`0600`) | **Gemini Pro** & **Gemini Flash** via `cloudcode-pa.googleapis.com` | `Save Active`, Browser PKCE OAuth |

- **Non-destructive:** Switching never kills running CLI or Desktop IDE processes; newly started CLI sessions pick up the switched account immediately.
- **Remote sign-in (login link):** In **Add Account**, switch **Sign in on** to **Remote Link** to create a one-time login link without opening a browser on this Mac. Send it to whoever owns the account; once they sign in, their browser lands on an unreachable `127.0.0.1` / `localhost` page — ask them to copy the full URL from the address bar and paste it into **Paste that URL here**. The same link and paste field are available while a **This Mac** sign-in is waiting. A pending link lasts 10 minutes and survives closing the Menu Bar popover (the sheet reopens with it).
- **On-demand refresh:** Refreshes quotas only when opening the Menu Bar popover or clicking **Refresh** (no background polling or automatic switching).
- **Utilities:** **Launch at Login**, customizable **Global Hotkey** (`⌘⇧A` default), and **Diagnostics**.

### Install or Build Agent Switch

#### Option A: Homebrew Cask (Local Formula or Tap)

```bash
brew install --cask ./Casks/agent-switch.rb
```

#### Option B: Build `.app` & `.dmg` from Source

```bash
# Run Swift unit tests (31 hermetic tests across all 4 providers, OAuth loopback, & profile store)
swift test --package-path macos

# Build Agent Switch.app and Agent-Switch.dmg
chmod +x macos/scripts/build-app.sh
./macos/scripts/build-app.sh --dmg

# Install to /Applications and launch
rm -rf "/Applications/Agent Switch.app"
cp -R "macos/dist/Agent Switch.app" "/Applications/"
open -a "Agent Switch"
```

---

## Requirements

- **macOS 14+** (uses `/usr/bin/security` only for `agy` and `claude` active Keychain slots)
- **Xcode / Swift 5.10+** (only needed to build **Agent Switch** from source)
- **Node.js >= 22.18** (native TypeScript execution for CLI & tests; tested on Node 24)
- **Antigravity CLI (`agy`)**, **Codex CLI (`codex`)**, **Claude Code (`claude`)**, or **Gemini CLI (`gemini`)**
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

## CLI Quick Start (`agy` & `codex`)

### Antigravity (`agy`)

```bash
agy-switcher save pro1   # Snapshot active `agy` Keychain session as `pro1`
# Re-authenticate in `agy` with your second Google account, then:
agy-switcher save pro2

agy-switcher ls          # List saved profiles with tier, 5h & weekly quotas + reset times
agy-switcher use pro2    # Switch active `agy` Keychain session & sync fallback files
agy-switcher best        # Switch to the account with the highest available quota
agy-switcher             # Launch interactive TTY picker
```

### Codex (`codex`)

```bash
agy-switcher codex save work            # Snapshot ~/.codex/auth.json
agy-switcher codex apikey dev sk-...    # Save an OpenAI API key fallback profile
agy-switcher codex ls                   # List Codex profiles with 5h / Spend Limit / Weekly quotas
agy-switcher codex status               # Show active ~/.codex/auth.json identity & limits
agy-switcher codex use work             # Switch ~/.codex/auth.json cleanly
agy-switcher codex best                 # Auto-pick highest available Codex account (or API key fallback)
agy-switcher codex rm dev               # Remove a saved Codex profile
```

---

## CLI Reference

| Command | Description |
| --- | --- |
| `agy-switcher` *(TTY)* | Open interactive Antigravity picker (`↑/↓` or `j/k` move, `Enter` switch, `b` switch best, `q` quit) |
| `agy-switcher save <alias> [--force\|-f]` | Snapshot the active Antigravity session under `~/.config/agy-switcher/profiles/antigravity/<alias>.json` |
| `agy-switcher ls [--json] [--no-quota]` | List Antigravity profiles with tier, Gemini, Claude/GPT 5h & Weekly quotas + reset times |
| `agy-switcher use <alias>` | Switch Antigravity Keychain slot (`gemini:antigravity`) and sync fallback files (`0600`) |
| `agy-switcher best [--dry-run]` | Score all Antigravity profiles and switch to the highest usable account |
| `agy-switcher status [--json] [--no-quota]` | Show active Antigravity email, matched alias, and quota breakdown |
| `agy-switcher rm <alias>` | Delete a saved Antigravity profile file |
| `agy-switcher codex [save\|apikey\|ls\|use\|best\|status\|rm]` | Manage Codex profiles in `~/.config/agy-switcher/profiles/codex/` & `~/.codex/auth.json` |
| `agy-switcher -h \| --help` | Show CLI help |
| `agy-switcher -v \| --version` | Show CLI version |

---

## Paseo Desktop Plugin

The `plugin/` directory is a self-contained Paseo plugin (`>= 0.13.0`) built with `@getpaseo/plugin` and Hermes-compatible React Native primitives:

- **Provider Switcher (`Antigravity` | `Codex`):** Inspect quotas (including Codex 5h, Weekly, and Business/Enterprise Spend Limits), save active CLI sessions, remove profiles, or switch in 1 click.
- **Settings Screen, Global Screen & Workspace Panel:** Available in `settings`, `global`, `workspace`, and `explorer`.
- **Command Center Actions:**
  - `Antigravity: Open Account Switcher`
  - `Antigravity: Switch to Best Quota Account`
  - `Codex: Switch to Best Quota Account`

### Installing in Paseo

Install directly via Paseo's plugin manager using the Git repository URL:

```text
https://github.com/daymanondev/agy-switcher.git
```

Do not manually copy or hot-patch files into `~/.paseo/plugins/` while Paseo is running.

---

## How It Works & Security Model

Full specification: [docs/KEYCHAIN_CONTRACT.md](docs/KEYCHAIN_CONTRACT.md).

1. **Folder Profile Storage (`0600`):** Saved profiles are stored as plain JSON files under `~/.config/agy-switcher/profiles/<provider>/<alias>.json` (`0700` directories, `0600` files). Codex and Gemini CLI make zero Keychain calls; Keychain is only touched for the active session slots inherently owned by `agy` (`gemini:antigravity`) and `claude` (`Claude Code-credentials`).
2. **Atomic File Sync (`0600`):** Every JSON credential write uses a same-directory temp file + `chmod 0600` + `rename(2)`.
3. **Token Refresh Safety:** Antigravity refreshes expired tokens in memory only during quota checks; Codex, Claude Code, and Gemini CLI persist rotated refresh tokens back to their saved profile JSON file (and active session targets if active).
4. **OAuth Client Discovery:** Zero Google OAuth client secrets are committed to this repository. Installed-app credentials are auto-extracted locally from your `agy` or `gemini` CLI installation and cached outside the repo under `~/.config/agy-switcher/` (`0600`).

### Environment Variables

| Variable | Purpose |
| --- | --- |
| `AGY_PROFILES_DIR` | Override saved profiles root directory (default: `~/.config/agy-switcher/profiles`) |
| `AGY_BIN` / `GEMINI_BIN` | Override path to local `agy` or `gemini` CLI for OAuth discovery |
| `AGY_OAUTH_CLIENT_ID` / `AGY_OAUTH_CLIENT_SECRET` | Override Antigravity Google OAuth client credentials |
| `GEMINI_CLI_OAUTH_CLIENT_ID` / `GEMINI_CLI_OAUTH_CLIENT_SECRET` | Override Gemini CLI Google OAuth client credentials |
| `AGY_SECURITY_BIN` | Override `/usr/bin/security` path (useful in tests) |
| `CODEX_HOME` / `CODEX_USAGE_URL` / `CODEX_TOKEN_URL` | Override OpenAI Codex paths & endpoints |
| `CLAUDE_USAGE_URL` / `CLAUDE_TOKEN_URL` | Override Claude Code endpoints |
| `GEMINI_CLI_API_BASE_URL` / `GEMINI_CLI_TOKEN_URL` | Override Gemini CLI endpoints |

---

## Development

```bash
# macOS Native App (Swift)
swift test --package-path macos
./macos/scripts/build-app.sh --dmg

# CLI & Paseo Plugin (Node/TypeScript)
npm run sync:plugin-core        # Sync src/core/ into plugin/server/core/
npm run sync:plugin-core:check  # Verify zero drift between src/core/ and plugin/server/core/
npm run typecheck               # Run tsc --noEmit
npm run check:bundle            # Build & validate Hermes client + CJS server bundles from git-tracked files
npm test                        # Run all unit, CLI, plugin, and 4-tier E2E tests
npm run check                   # Run all Node/TS checks above
```

---

## Disclaimer

`agy-switcher` and **Agent Switch** interact with macOS Keychain, `~/.codex/auth.json`, `~/.claude.json`, `~/.gemini/`, and internal endpoints used by **Antigravity CLI**, **Codex CLI**, **Claude Code**, and **Gemini CLI**. Internal API payloads may change across CLI releases. This project is not affiliated with or endorsed by Google, OpenAI, or Anthropic.
