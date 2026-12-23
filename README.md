<div align="center">

# Agent Switcher

**One-click account switcher & live quota monitor for AI coding CLIs on macOS.**

Antigravity (`agy`) · Codex (`codex`) · Claude Code (`claude`) · Gemini CLI (`gemini`)

<p>
  <a href="https://github.com/daymanondev/agent-switcher/releases/latest"><img src="https://img.shields.io/github/v/release/daymanondev/agent-switcher?style=flat-square" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.10+" />
  <img src="https://img.shields.io/badge/Node.js-22.18%2B-339933?style=flat-square&logo=node.js&logoColor=white" alt="Node.js 22.18+" />
  <a href="LICENSE"><img src="https://img.shields.io/github/license/daymanondev/agent-switcher?style=flat-square" alt="License: MIT" /></a>
</p>

<p>
  <a href="#features">Features</a> ·
  <a href="#quick-install">Quick Install</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#cli-reference">CLI Reference</a> ·
  <a href="#how-it-works--security">Security</a>
</p>

<p>
  <img src="docs/assets/preview.png" alt="Agent Switch macOS Menu Bar popover" width="400" />
</p>

</div>

AI coding CLIs each store only one active login at a time, so juggling personal, Pro, Team, or Enterprise accounts normally forces repeated `/logout` and browser sign-ins. **Agent Switcher** saves each account locally and lets you switch in one click or one command while tracking **5-hour**, **Weekly**, **Spend Limit**, and **Model** quotas with live reset countdowns — without killing running CLI or IDE sessions.

| Interface | Best For | Supported CLIs |
| --- | --- | --- |
| **Agent Switch** (`macos/`) | Native macOS Menu Bar app (`⌘⇧A`, live quotas, 1-click & `Switch Best`, browser & remote link sign-in, encrypted Export/Import) | **Antigravity, Codex, Claude Code, Gemini CLI** |
| **CLI** (`agy-switcher` / `agys`) | Interactive terminal picker, scripts, quick quota tables, encrypted Export/Import (`--provider` for all 4 CLIs) | **Antigravity, Codex** *(export/import: all 4)* |
| **Paseo Plugin** (`plugin/`) | Settings, Global Screen, Workspace Panel & Command Center inside Paseo Desktop (`>= 0.13.0`) | **Antigravity, Codex** |

> [!NOTE]
> This repository was renamed from `agy-switcher` to **`agent-switcher`**. The CLI command (`agy-switcher` / `agys`), Paseo plugin ID, and profile directory (`~/.config/agy-switcher`) keep their original names for backward compatibility.

---

## Features

- **One-Click & Smart Switching (`Switch Best`):** Switch directly to any saved profile or automatically pick the account with the most usable quota remaining.
- **Live Quota & Reset Countdowns:** Track 5h, Weekly, Spend Limit (Business/Enterprise), Unlimited Credits, Sonnet/Opus Weekly, and Gemini Pro/Flash buckets — refreshed on demand when you open the popover or click **Refresh** (no background polling or automatic switching).
- **Flexible Account Onboarding:** Snapshot an active CLI session (`Save Active`), sign in via native browser PKCE OAuth, add an `OPENAI_API_KEY` (Codex), or generate a **Remote Login Link** to sign in from another machine.
- **Non-Destructive:** Never kills running CLI or Desktop IDE processes; newly started CLI sessions pick up the switched account immediately.
- **Portable Export & Import:** Export or import any individual account as a `0600` JSON file or copy/pasteable `agyswitch1:...` text — optionally encrypted with AES-256-GCM + PBKDF2-SHA256 passphrase — fully interoperable between **Agent Switch** and the CLI.
- **Native & Lightweight:** Pure SwiftUI + AppKit Menu Bar app (`LSUIElement`, hidden from Dock) with **Launch at Login**, customizable **Global Hotkey** (`⌘⇧A` default), and **Diagnostics**.
- **Local & Private:** Saved profiles live outside this repository in `~/.config/agy-switcher/profiles/<provider>/<alias>.json` (`0600`) with zero hardcoded OAuth secrets.

---

## Supported Providers

| Provider | Quotas Tracked | Onboarding |
| --- | --- | --- |
| **Antigravity** (`agy`) | Gemini 5h & Weekly | `Save Active`, Browser OAuth, Remote Link |
| **Codex** (`codex`) | 5h, Weekly, Spend Limit / Credits | `Save Active`, Browser OAuth, Remote Link, `OPENAI_API_KEY` |
| **Claude Code** (`claude`) | 5h, Weekly, Sonnet/Opus Weekly | `Save Active`, Browser OAuth, Remote Link |
| **Gemini CLI** (`gemini`) | Gemini Pro & Gemini Flash | `Save Active`, Browser OAuth, Remote Link |

---

## Quick Install

### Requirements

- **macOS 14+**
- **Xcode / Swift 5.10+** *(only if building from source)*
- **Node.js `>= 22.18`** *(only for the CLI & tests)*
- At least one supported CLI (`agy`, `codex`, `claude`, or `gemini`)

### 1. macOS Menu Bar App (Agent Switch)

**Option A: Download `.dmg` (Fastest)**

Download `Agent-Switch.dmg` from [GitHub Releases](https://github.com/daymanondev/agent-switcher/releases/latest), drag **Agent Switch.app** into **Applications**, and open it.

**Option B: Homebrew Cask**

```bash
brew tap daymanondev/agent-switcher https://github.com/daymanondev/agent-switcher.git
brew install --cask --no-quarantine agent-switch
```

> Because the release app is ad-hoc signed, if macOS Gatekeeper blocks opening a downloaded `.dmg`, run `xattr -cr "/Applications/Agent Switch.app"`.

<details>
<summary>Build from source (requires Xcode / Swift 5.10+)</summary>

```bash
git clone https://github.com/daymanondev/agent-switcher.git
cd agent-switcher
chmod +x macos/scripts/build-app.sh
./macos/scripts/build-app.sh --dmg
rm -rf "/Applications/Agent Switch.app"
cp -R "macos/dist/Agent Switch.app" "/Applications/"
open -a "Agent Switch"
```

</details>

### 2. CLI (`agy-switcher` / `agys`)

```bash
git clone https://github.com/daymanondev/agent-switcher.git
cd agent-switcher
npm install
npm link
```

This exposes both `agy-switcher` and the short alias `agys` on your `PATH`. *(If you already cloned the repo above, just run `npm install && npm link`.)*

### 3. Paseo Desktop Plugin

Install directly via Paseo's plugin manager (`>= 0.13.0`) using the Git repository URL:

```text
https://github.com/daymanondev/agent-switcher.git
```

Available Command Center actions:
- `Antigravity: Open Account Switcher`
- `Antigravity: Switch to Best Quota Account`
- `Codex: Switch to Best Quota Account`

> Do not manually copy or hot-patch files into `~/.paseo/plugins/` while Paseo is running.

---

## Quick Start

### Menu Bar App (Agent Switch)

1. Open **Agent Switch** from the macOS Menu Bar or press `⌘⇧A`.
2. Click **Save Active** to snapshot your current CLI login, or click **Add Account** to sign in with another account.
3. Click any profile to switch immediately, or click **Switch Best** to pick the account with the highest available quota.

<details>
<summary>Remote Sign-In (Login Link)</summary>

In **Add Account**, switch **Sign in on** to **Remote Link** to create a one-time login link without opening a browser on this Mac. Send it to whoever owns the account; after they sign in, their browser lands on an unreachable `127.0.0.1` / `localhost` page — ask them to copy the full URL from the address bar and paste it into **Paste that URL here**.

The same link and paste field are available while a **This Mac** sign-in is waiting. A pending link lasts 10 minutes and survives closing the Menu Bar popover (the sheet reopens with it).

</details>

<details>
<summary>Export & Import Credentials (Per Account)</summary>

- **Export:** Click `⋯` on any account card and choose **Export Credential…**. Passphrase encryption (**AES-256-GCM + PBKDF2-SHA256**) is enabled by default (you can turn it off for plain JSON/text if needed, with a warning). Choose **Save File…** to write an atomic `0600` `.agyswitch.json` file, or **Copy Text** to copy a compact `agyswitch1:...` string for chat or AirDrop.
- **Import:** Click **Import** in the bottom bar, choose **From File** or **Paste Text** (accepts encrypted/unencrypted bundles as well as raw saved profile `<alias>.json` files), review the auto-detected provider and email, adjust the alias or enable overwrite if needed, and click **Import Profile**.

> **Note:** OpenAI (**Codex**) and Anthropic (**Claude Code**) rotate refresh tokens. Moving an account to a new Mac works cleanly, but using the same account concurrently on two Macs may sign out the other session.

</details>

### CLI (`agy-switcher` / `agys`)

`agys` is a drop-in alias for `agy-switcher`.

#### Antigravity (`agy`)

```bash
agy-switcher save pro1   # Snapshot active `agy` session as `pro1`
# Re-authenticate in `agy` with your second Google account, then:
agy-switcher save pro2

agy-switcher ls          # List profiles with tier, 5h & weekly quotas + reset times
agy-switcher use pro2    # Switch active `agy` session & sync fallback files
agy-switcher best        # Switch to the account with the highest available quota
agy-switcher             # Launch interactive TTY picker
```

#### Codex (`codex`)

```bash
agy-switcher codex save work            # Snapshot ~/.codex/auth.json
agy-switcher codex apikey dev sk-...    # Save an OpenAI API key fallback profile
agy-switcher codex ls                   # List Codex profiles with 5h / Spend Limit / Weekly quotas
agy-switcher codex status               # Show active ~/.codex/auth.json identity & limits
agy-switcher codex use work             # Switch ~/.codex/auth.json cleanly
agy-switcher codex best                 # Auto-pick highest available Codex account (or API key fallback)
agy-switcher codex rm dev               # Remove a saved Codex profile
```

#### Export & Import Credentials

```bash
# Print encrypted agyswitch1:... text to stdout (warnings go to stderr, safe to pipe to pbcopy)
agy-switcher export pro1 -p "passphrase"

# Save an atomic 0600 JSON bundle file
agy-switcher codex export work -o work.agyswitch.json -p "passphrase"

# Export any provider (antigravity | codex | claude | gemini)
agy-switcher export main --provider claude -o claude-main.agyswitch.json -p "passphrase"

# Import from file with a new alias
agy-switcher import work.agyswitch.json -p "passphrase" --alias work-mac2

# Import from stdin using AGY_CREDENTIAL_PASSWORD (and overwrite if alias exists)
pbpaste | AGY_CREDENTIAL_PASSWORD="passphrase" agy-switcher import - --force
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
| `agy-switcher export <alias> [--provider <p>] [-o <file>] [-p <pass>] [--plain] [--json]` | Export a single account as encrypted/plain `agyswitch1:` text or `0600` JSON file |
| `agy-switcher import <file\|text\|-> [--alias <name>] [-p <pass>] [--force] [--provider <p>]` | Import an account bundle (or raw profile JSON) into local profile storage (`0600`) |
| `agy-switcher codex [save\|apikey\|ls\|use\|best\|status\|rm\|export\|import]` | Manage Codex profiles in `~/.config/agy-switcher/profiles/codex/` & `~/.codex/auth.json` |
| `agy-switcher -h \| --help` | Show CLI help |
| `agy-switcher -v \| --version` | Show CLI version |

---

## How It Works & Security

Full specification: [docs/KEYCHAIN_CONTRACT.md](docs/KEYCHAIN_CONTRACT.md).

1. **Folder Profile Storage (`0600`):** Saved profiles are stored as plain JSON files under `~/.config/agy-switcher/profiles/<provider>/<alias>.json` (`0700` directories, `0600` files). Codex and Gemini CLI make zero Keychain calls; Keychain is only touched for the active session slots inherently owned by `agy` (`gemini:antigravity`) and `claude` (`Claude Code-credentials`).
2. **Atomic File Sync (`0600`):** Every JSON credential write uses a same-directory temp file + `chmod 0600` + `rename(2)`.
3. **Token Refresh Safety:** Antigravity refreshes expired tokens in memory only during quota checks; Codex, Claude Code, and Gemini CLI persist rotated refresh tokens back to their saved profile JSON file (and active session targets if active).
4. **Zero Hardcoded OAuth Secrets:** Installed-app Google OAuth credentials are auto-discovered locally from your `agy` or `gemini` CLI installation and cached outside the repo under `~/.config/agy-switcher/` (`0600`).
5. **Encrypted Portable Bundles:** Per-account exports use **PBKDF2-HMAC-SHA256** (`210,000` iterations) + **AES-256-GCM** with provider-bound AAD (`agent-switch-credential:v1:<provider>`), written atomically with mode `0600`. Importing writes only to `~/.config/agy-switcher/profiles/<provider>/<alias>.json` (`0600`) without altering active Keychain or CLI sessions.

<details>
<summary>Local targets updated on switch & quota sources</summary>

| Provider | Local Target Updated on Switch | Live Quota Source |
| --- | --- | --- |
| **Antigravity** (`agy`) | `gemini:antigravity` Keychain + `~/.gemini/jetski-standalone-oauth-token` + `~/.gemini/antigravity-cli/antigravity-oauth-token` (CLI-only; Desktop IDE stays separate) | Gemini **5h** & **Weekly** via isolated `agy usage --json` (or Cloud Code HTTP fallback) |
| **Codex** (`codex`) | `~/.codex/auth.json` (`0600`) | **5h**, **Weekly**, **Spend Limit** (Business/Enterprise), or **Unlimited Credits** via `chatgpt.com/backend-api/wham/usage` |
| **Claude** (`claude`) | `Claude Code-credentials` Keychain (`claudeAiOauth` updated, preserving `mcpOAuth`) | **5h**, **Weekly**, & **Sonnet/Opus Weekly** via `api.anthropic.com/api/oauth/usage` |
| **Gemini CLI** (`gemini`) | `~/.gemini/oauth_creds.json` + `~/.gemini/google_accounts.json` (`0600`) | **Gemini Pro** & **Gemini Flash** via `cloudcode-pa.googleapis.com` |

</details>

<details>
<summary>Environment variables</summary>

| Variable | Purpose |
| --- | --- |
| `AGY_CREDENTIAL_PASSWORD` | Default passphrase for CLI `export` / `import` commands (avoids passing `-p` on the command line) |
| `AGY_PROFILES_DIR` | Override saved profiles root directory (default: `~/.config/agy-switcher/profiles`) |
| `AGY_BIN` / `GEMINI_BIN` | Override path to local `agy` or `gemini` CLI for OAuth discovery |
| `AGY_OAUTH_CLIENT_ID` / `AGY_OAUTH_CLIENT_SECRET` | Override Antigravity Google OAuth client credentials |
| `GEMINI_CLI_OAUTH_CLIENT_ID` / `GEMINI_CLI_OAUTH_CLIENT_SECRET` | Override Gemini CLI Google OAuth client credentials |
| `AGY_SECURITY_BIN` | Override `/usr/bin/security` path (useful in tests) |
| `CODEX_HOME` / `CODEX_USAGE_URL` / `CODEX_TOKEN_URL` | Override OpenAI Codex paths & endpoints |
| `CLAUDE_USAGE_URL` / `CLAUDE_TOKEN_URL` | Override Claude Code endpoints |
| `GEMINI_CLI_API_BASE_URL` / `GEMINI_CLI_TOKEN_URL` | Override Gemini CLI endpoints |

</details>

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

## Disclaimer & License

`agent-switcher` / `agy-switcher` and **Agent Switch** interact with macOS Keychain, `~/.codex/auth.json`, `~/.claude.json`, `~/.gemini/`, and internal endpoints used by **Antigravity CLI**, **Codex CLI**, **Claude Code**, and **Gemini CLI**. Internal API payloads may change across CLI releases. This project is not affiliated with or endorsed by Google, OpenAI, or Anthropic.

Licensed under the [MIT License](LICENSE).
