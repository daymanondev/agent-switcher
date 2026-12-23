# Shared Credential & Profile Storage Contract

This document defines the canonical credential storage contract shared by **Agent Switch** (`macos/`) and the TypeScript CLI / Paseo plugin (`src/core/`, `plugin/`). Both implementations MUST read and write these exact formats so profiles stay 100% interoperable in both directions.

---

## 1. Common Rules

### Alias Format
- Profile aliases must match `^[a-zA-Z0-9_-]+$` after trimming whitespace.

### Saved Profile Folder Storage
All saved profile snapshots for every provider live as plain UTF-8 JSON files inside a shared local directory (not in macOS Keychain):

- **Root Directory Resolution:**
  1. `AGY_PROFILES_DIR` environment variable (if set and non-empty).
  2. `${XDG_CONFIG_HOME}/agy-switcher/profiles` (if `XDG_CONFIG_HOME` is set and non-empty).
  3. `~/.config/agy-switcher/profiles` (default).
- **Per-Provider Layout:**
  - `<profilesRoot>/antigravity/<alias>.json`
  - `<profilesRoot>/codex/<alias>.json`
  - `<profilesRoot>/claude/<alias>.json`
  - `<profilesRoot>/gemini/<alias>.json`
- **Permissions & Format:**
  - `<profilesRoot>` and `<profilesRoot>/<provider>` directories are created with POSIX mode `0700`.
  - Each `<alias>.json` file is written atomically with mode `0600` (`-rw-------`) as pretty-printed UTF-8 JSON (with trailing newline).
  - Readers also tolerate `go-keyring-base64:<base64(UTF8(JSON))>` payloads for backward compatibility.
  - `dump-keychain` is never called during normal operation.

### Active-Slot Keychain Encoding (`go-keyring-base64`)
Only external CLIs whose own active session inherently lives in macOS Keychain (`agy` and `claude`) touch `/usr/bin/security` (`find-generic-password`, `add-generic-password -U`):
- `agy` active slot (`gemini:antigravity`) uses `go-keyring-base64:<base64(UTF8(JSON(payload)))>`.
- `claude` active slot (`Claude Code-credentials:<username>`) uses plain UTF-8 JSON as written by `claude` CLI.
- `codex` and `gemini` make **zero** Keychain calls.

### Atomic File Synchronization
- Local JSON credential files are written atomically in the target directory:
  1. Ensure parent directory exists (`mkdir -p`, `0700` for profile folders).
  2. Write payload to a hidden temp file in the same directory.
  3. Set POSIX mode `0600` (`-rw-------`).
  4. Atomically replace target via `rename(2)`.

---

## 2. Antigravity (`antigravity`)

- **Saved Profile File:** `<profilesRoot>/antigravity/<alias>.json` (plain JSON, mode `0600`)
- **Active Keychain Slot:** Service `"gemini"`, Account `"antigravity"`
- **Active Fallback File Paths:**
  - `~/.gemini/jetski-standalone-oauth-token` (plain unprefixed JSON, mode `0600`)
  - `~/.gemini/antigravity-cli/antigravity-oauth-token` (plain unprefixed JSON, mode `0600`, used by `agy` 1.5+)

### Payload Schema (`AntigravityPayload`)
```json
{
  "token": {
    "access_token": "ya29...",
    "token_type": "Bearer",
    "refresh_token": "1//...",
    "expiry": "2026-12-10T12:00:00.000Z",
    "expires_in": 3599
  },
  "auth_method": "consumer",
  "id_token_email": "user@example.com"
}
```

### Operational Rules
- **Save Active:** Read active session from `gemini:antigravity` Keychain slot (falling back to `~/.gemini/antigravity-cli/antigravity-oauth-token` or `~/.gemini/jetski-standalone-oauth-token` if Keychain is empty/unavailable) and save as `<profilesRoot>/antigravity/<alias>.json` (`0600`).
- **Switch Profile:** Read `<profilesRoot>/antigravity/<alias>.json`, normalize `"oauth"` -> `"consumer"` if needed, update `gemini:antigravity` in Keychain, and atomically write plain JSON (`0600`) to `~/.gemini/jetski-standalone-oauth-token` and `~/.gemini/antigravity-cli/antigravity-oauth-token`.
- **Quota Refresh:** Refresh expired `access_token`s **in memory only**; never overwrite saved files or Keychain entries during read-only quota checks.
- **OAuth Client Discovery:** Resolve from `AGY_OAUTH_CLIENT_ID` / `AGY_OAUTH_CLIENT_SECRET`, then `~/.config/agy-switcher/oauth.json` (`0600`), then auto-extract installed-app credentials from the local `agy` binary.

---

## 3. Codex (`codex`)

- **Saved Profile File:** `<profilesRoot>/codex/<alias>.json` (plain JSON, mode `0600`)
- **Active Credential File Path:** `~/.codex/auth.json` (plain unprefixed JSON, mode `0600`)
- **Keychain Usage:** None (zero Keychain calls).

### Payload Schema (`CodexAuthPayload`)
Matches OpenAI Codex CLI's `~/.codex/auth.json` format verbatim:

#### ChatGPT OAuth Mode
```json
{
  "auth_mode": "chatgpt",
  "OPENAI_API_KEY": null,
  "tokens": {
    "id_token": "eyJ...",
    "access_token": "eyJ...",
    "refresh_token": "rt_...",
    "account_id": "org-or-account-uuid"
  },
  "last_refresh": "2026-12-10T11:00:00.000Z"
}
```

#### API Key Mode
```json
{
  "auth_mode": "apikey",
  "OPENAI_API_KEY": "sk-...",
  "tokens": null,
  "last_refresh": null
}
```

### Operational Rules
- **Save Active:** Read `~/.codex/auth.json` and store plain JSON under `<profilesRoot>/codex/<alias>.json` (`0600`).
- **Switch Profile:** Read `<profilesRoot>/codex/<alias>.json` and atomically write plain JSON to `~/.codex/auth.json` (`0600`).
- **Active Profile Matching:** Match `~/.codex/auth.json` against saved profiles by comparing:
  1. `tokens.refresh_token` (when non-empty), OR
  2. `tokens.account_id` + decoded JWT `email` (handles rotated refresh tokens), OR
  3. `OPENAI_API_KEY` (for API-key profiles).
- **Refresh-Token Rotation Persistence:** OpenAI rotates `refresh_token` on `/oauth/token` refresh (`refresh_token` is single-use or rolling). Whenever a refresh succeeds during quota checks or token renewal, the updated `CodexAuthPayload` MUST be persisted back to `<profilesRoot>/codex/<alias>.json` (`0600`), and if that profile is currently active, atomically synced to `~/.codex/auth.json` (`0600`).

---

## 4. Claude Code (`claude`)

- **Saved Profile File:** `<profilesRoot>/claude/<alias>.json` (plain JSON, mode `0600`)
- **Active Claude Code Keychain Service:** `"Claude Code-credentials"` (account: `<NSUserName()>`)
- **Metadata File Path:** `~/.claude.json` (`oauthAccount` object when present)

### Payload Schema (`ClaudeProfilePayload`)
```json
{
  "claudeAiOauth": {
    "accessToken": "sk-ant-oat01-...",
    "refreshToken": "sk-ant-ort01-...",
    "expiresAt": 1796889999000,
    "refreshTokenExpiresAt": 1799481999000,
    "scopes": ["user:inference", "user:profile"],
    "subscriptionType": "max",
    "rateLimitTier": "default_claude_max_20x"
  },
  "email": "user@example.com",
  "displayName": "Example User",
  "organizationUuid": "org-uuid",
  "accountUuid": "acct-uuid"
}
```

### Operational Rules
- **Save Active:** Read `Claude Code-credentials:<username>` from macOS Keychain (plain UTF-8 JSON stored by `claude` CLI) plus optional `oauthAccount` metadata from `~/.claude.json`, and store as `<profilesRoot>/claude/<alias>.json` (`0600`).
- **Switch Profile:** Write `claudeAiOauth` back into `Claude Code-credentials:<username>` while **preserving** any unrelated keys (such as `mcpOAuth`) already stored in `Claude Code-credentials:<username>`.
- **Quota & Refresh:** Query `GET https://api.anthropic.com/api/oauth/usage` with `Authorization: Bearer <accessToken>` and `anthropic-beta: oauth-2025-04-20`; refresh expired tokens via `POST https://console.anthropic.com/v1/oauth/token` and persist rotated refresh tokens back to `<profilesRoot>/claude/<alias>.json` (and `Claude Code-credentials:<username>` if active).

---

## 5. Gemini CLI (`gemini`)

- **Saved Profile File:** `<profilesRoot>/gemini/<alias>.json` (plain JSON, mode `0600`)
- **Active Credential Files:**
  - `~/.gemini/oauth_creds.json` (plain unprefixed JSON, mode `0600`)
  - `~/.gemini/google_accounts.json` (`{ "active": "<email>", "old": [...] }`, optional sync)
- **Keychain Usage:** None (zero Keychain calls).

### Payload Schema (`GeminiCLIProfilePayload`)
```json
{
  "access_token": "ya29...",
  "refresh_token": "1//...",
  "scope": "https://www.googleapis.com/auth/cloud-platform ...",
  "token_type": "Bearer",
  "id_token": "eyJ...",
  "expiry_date": 1796889999000,
  "email": "user@example.com"
}
```

### Operational Rules
- **Save Active:** Snapshot `~/.gemini/oauth_creds.json` (and active email from `~/.gemini/google_accounts.json` or JWT `id_token`) into `<profilesRoot>/gemini/<alias>.json` (`0600`).
- **Switch Profile:** Atomically write `~/.gemini/oauth_creds.json` (`0600`) without `email` extra metadata when writing standard OAuth creds (or preserving standard Google OAuth fields), and update `~/.gemini/google_accounts.json` `active` email cleanly without disturbing `agy` Keychain entries (`gemini:antigravity`).
- **OAuth Client Discovery:** Resolve from `GEMINI_CLI_OAUTH_CLIENT_ID` / `GEMINI_CLI_OAUTH_CLIENT_SECRET`, then `~/.config/agy-switcher/gemini-oauth.json` (`0600`), then auto-extract installed-app credentials from the local `@google/gemini-cli-core` installation (`oauth2.js`). Never commit real OAuth secrets into the repository.

---

## 6. Portable Per-Account Export & Import Format

Both **Agent Switch** (`macos/`) and the TypeScript CLI (`src/core/`, `src/cli/`) share a portable single-account credential bundle format so accounts can be exported and imported freely between macOS UI and CLI, as either a JSON file or a copy/pasteable text string.

### JSON Envelope (`format: "agent-switch-credential"`, `version: 1`)

Common top-level fields:
- `format`: `"agent-switch-credential"`
- `version`: `1`
- `provider`: `"antigravity" | "codex" | "claude" | "gemini"`
- `alias`: string matching `^[a-zA-Z0-9_-]+$`
- `exportedAt`: RFC3339 / ISO-8601 UTC timestamp string
- `encrypted`: `boolean`

#### Unencrypted (`encrypted: false`)
```json
{
  "format": "agent-switch-credential",
  "version": 1,
  "provider": "codex",
  "alias": "work",
  "exportedAt": "2026-12-23T07:00:00.000Z",
  "encrypted": false,
  "payload": {
    "auth_mode": "chatgpt",
    "OPENAI_API_KEY": null,
    "tokens": { "..." : "..." },
    "last_refresh": "2026-12-23T06:00:00.000Z"
  }
}
```

#### Encrypted (`encrypted: true`)
```json
{
  "format": "agent-switch-credential",
  "version": 1,
  "provider": "codex",
  "alias": "work",
  "exportedAt": "2026-12-23T07:00:00.000Z",
  "encrypted": true,
  "kdf": {
    "algorithm": "pbkdf2-sha256",
    "iterations": 210000,
    "salt": "<standard base64 of 16 random bytes>"
  },
  "cipher": {
    "algorithm": "aes-256-gcm",
    "nonce": "<standard base64 of 12 random bytes>",
    "ciphertext": "<standard base64>",
    "tag": "<standard base64 of 16-byte GCM authentication tag>"
  }
}
```

- **Key Derivation:** PBKDF2-HMAC-SHA256 over the UTF-8 passphrase bytes, default `210000` iterations, 16-byte random salt, 32-byte (256-bit) derived key.
- **Iteration Bounds on Decode:** Implementations MUST accept `10_000 <= iterations <= 5_000_000` and reject values outside this range.
- **Cipher:** AES-256-GCM with a 12-byte random nonce and 16-byte authentication tag.
- **Plaintext:** UTF-8 JSON bytes of the canonical provider profile object (Sections 2–5).
- **GCM Associated Authenticated Data (AAD):** UTF-8 bytes of `"agent-switch-credential:v1:<provider>"`, binding `provider` to the ciphertext so tampering with `provider` fails GCM authentication.

### Compact Shareable Text Format (`agyswitch1:`)
- Format: `agyswitch1:<base64url-no-padding(UTF8(compact JSON of envelope))>`
- Decoders MUST trim surrounding whitespace and strip interior whitespace/newlines inside the base64url body before decoding (handles chat line wrapping).

### Universal Import Input Support
Importers MUST accept all three input shapes:
1. `agyswitch1:<base64url>` shareable text.
2. Raw JSON envelope (`format === "agent-switch-credential"`, `version === 1`).
3. Unambiguous raw provider profile JSON fallback (for importing an existing `<alias>.json` directly):
   - `claude`: object has `claudeAiOauth` object with non-empty string `accessToken`.
   - `antigravity`: object has `token` object with non-empty string `access_token` and `refresh_token`.
   - `codex`: object has `OPENAI_API_KEY`, `auth_mode`, or `tokens` object with non-empty string `access_token`.
   - `gemini`: object has top-level non-empty string `access_token` (and none of `claudeAiOauth`, `token`, `tokens`).

### File Security & Import Semantics
- Exported files MUST be written atomically with POSIX mode `0600` (`-rw-------`).
- Suggested export filename: `<provider>-<alias>.agyswitch.json`.
- Importing writes ONLY to `<profilesRoot>/<provider>/<alias>.json` (`0600`) and MUST NOT modify active Keychain entries or active CLI session files.
