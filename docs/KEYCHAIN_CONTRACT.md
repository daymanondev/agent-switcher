# Shared macOS Keychain & Credential Storage Contract

This document defines the canonical credential storage contract shared by **Agent Switch** (`macos/`) and the TypeScript CLI / Paseo plugin (`src/core/`, `plugin/`). Both implementations MUST read and write these exact formats so profiles stay 100% interoperable in both directions.

---

## 1. Common Rules

### Alias Format
- Profile aliases must match `^[a-zA-Z0-9_-]+$` after trimming whitespace.

### Keychain Secret Encoding (`go-keyring-base64`)
- Stored secrets use the prefix:
  ```text
  go-keyring-base64:<base64(UTF8(JSON(payload)))>
  ```
- Readers should accept both `go-keyring-base64:`-prefixed payloads and raw unprefixed JSON for backward compatibility.
- Keychain operations shell out to `/usr/bin/security` (`find-generic-password`, `add-generic-password -U`, `delete-generic-password`, `dump-keychain`) so ACLs remain compatible across CLI tools and ad-hoc signed macOS app bundles without triggering repeated Keychain authorization prompts.

### Atomic File Synchronization
- Local JSON credential files are written atomically in the target directory:
  1. Ensure parent directory exists (`mkdir -p`).
  2. Write payload to a hidden temp file in the same directory.
  3. Set POSIX mode `0600` (`-rw-------`).
  4. Atomically replace target via `rename(2)`.

---

## 2. Antigravity (`antigravity`)

- **Keychain Service:** `"gemini"`
- **Active Slot Account:** `"antigravity"`
- **Saved Profile Account:** `"antigravity-profile:<alias>"`
- **Fallback File Paths:**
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
- **Save Active:** Snapshot `gemini:antigravity` into `gemini:antigravity-profile:<alias>`.
- **Switch Profile:** Copy `gemini:antigravity-profile:<alias>` into `gemini:antigravity`, normalize `"oauth"` -> `"consumer"` if needed, and atomically write plain JSON (`0600`) to `~/.gemini/jetski-standalone-oauth-token` and `~/.gemini/antigravity-cli/antigravity-oauth-token`.
- **Quota Refresh:** Refresh expired `access_token`s **in memory only**; never overwrite Keychain entries during read-only quota checks.
- **OAuth Client Discovery:** Resolve from `AGY_OAUTH_CLIENT_ID` / `AGY_OAUTH_CLIENT_SECRET`, then `~/.config/agy-switcher/oauth.json` (`0600`), then auto-extract installed-app credentials from the local `agy` binary.

---

## 3. Codex (`codex`)

- **Keychain Service:** `"codex-switcher"`
- **Saved Profile Account:** `"codex-profile:<alias>"`
- **Active Credential File Path:** `~/.codex/auth.json` (plain unprefixed JSON, mode `0600`)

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
- **Save Active:** Read `~/.codex/auth.json` and store encoded payload under `codex-switcher:codex-profile:<alias>`.
- **Switch Profile:** Read `codex-switcher:codex-profile:<alias>` and atomically write plain JSON to `~/.codex/auth.json` (`0600`).
- **Active Profile Matching:** Match `~/.codex/auth.json` against saved profiles by comparing:
  1. `tokens.refresh_token` (when non-empty), OR
  2. `tokens.account_id` + decoded JWT `email` (handles rotated refresh tokens), OR
  3. `OPENAI_API_KEY` (for API-key profiles).
- **Refresh-Token Rotation Persistence:** OpenAI rotates `refresh_token` on `/oauth/token` refresh (`refresh_token` is single-use or rolling). Whenever a refresh succeeds during quota checks or token renewal, the updated `CodexAuthPayload` MUST be persisted back to `codex-switcher:codex-profile:<alias>`, and if that profile is currently active, atomically synced to `~/.codex/auth.json` (`0600`).

---

## 4. Claude Code (`claude`)

- **Keychain Service (saved profiles):** `"claude-switcher"`
- **Saved Profile Account:** `"claude-profile:<alias>"`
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
- **Save Active:** Read `Claude Code-credentials:<username>` from macOS Keychain (plain UTF-8 JSON stored by `claude` CLI) plus optional `oauthAccount` metadata from `~/.claude.json`, and store as `claude-switcher:claude-profile:<alias>` using `go-keyring-base64:`.
- **Switch Profile:** Write `claudeAiOauth` back into `Claude Code-credentials:<username>` while **preserving** any unrelated keys (such as `mcpOAuth`) already stored in `Claude Code-credentials:<username>`.
- **Quota & Refresh:** Query `GET https://api.anthropic.com/api/oauth/usage` with `Authorization: Bearer <accessToken>` and `anthropic-beta: oauth-2025-04-20`; refresh expired tokens via `POST https://console.anthropic.com/v1/oauth/token` and persist rotated refresh tokens back to Keychain.

---

## 5. Gemini CLI (`gemini`)

- **Keychain Service (saved profiles):** `"gemini-cli-switcher"`
- **Saved Profile Account:** `"gemini-cli-profile:<alias>"`
- **Active Credential Files:**
  - `~/.gemini/oauth_creds.json` (plain unprefixed JSON, mode `0600`)
  - `~/.gemini/google_accounts.json` (`{ "active": "<email>", "old": [...] }`, optional sync)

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
- **Save Active:** Snapshot `~/.gemini/oauth_creds.json` (and active email from `~/.gemini/google_accounts.json` or JWT `id_token`) into `gemini-cli-switcher:gemini-cli-profile:<alias>`.
- **Switch Profile:** Atomically write `~/.gemini/oauth_creds.json` (`0600`) without `email` extra metadata when writing standard OAuth creds (or preserving standard Google OAuth fields), and update `~/.gemini/google_accounts.json` `active` email cleanly without disturbing `agy` Keychain entries (`gemini:antigravity`).
- **OAuth Client Discovery:** Resolve from `GEMINI_CLI_OAUTH_CLIENT_ID` / `GEMINI_CLI_OAUTH_CLIENT_SECRET`, then `~/.config/agy-switcher/gemini-oauth.json` (`0600`), then auto-extract installed-app credentials from the local `@google/gemini-cli-core` installation (`oauth2.js`). Never commit real OAuth secrets into the repository.
