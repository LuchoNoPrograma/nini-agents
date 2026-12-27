# agy-cli: Antigravity CLI (agy)

**Account boundary:** `fileOverlay`: on Linux, `--gemini_dir {runtimeRoot}/.gemini` scopes Antigravity CLI state to the profile runtime view and `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` forces file-based token storage at `.gemini/antigravity-cli/antigravity-oauth-token` without touching D-Bus Secret Service. Host `HOME`, `XDG_CONFIG_HOME`, and `DBUS_SESSION_BUS_ADDRESS` remain untouched so Git, `gh`, SSH, and user tools work normally.

The Antigravity CLI accepts `--gemini_dir` before subcommands and flags. The adapter keeps `antigravity-oauth-token` profile-local under `auth/`, scopes `authstore` with `ANTIGRAVITY_CREDENTIAL_SCOPE={profileId}`, and links declared shared and session state back to the native root.

## Install

[antigravity.google/docs/cli/install](https://antigravity.google/docs/cli/install)

Binary discovery: `%LOCALAPPDATA%\agy\bin\agy.exe` (Windows), `~/.local/bin/agy` or `~/.gemini/antigravity-cli/bin/agy` (macOS/Linux), then `agy` on PATH.

## Quickstart

```bash
nini-agents new agy-cli/luis
nini-agents launch agy-cli/luis          # or run the generated `agy-luis` alias
nini-agents exec agy-cli/luis -- -p /usage --output-format json
```

Profiles generate a canonical `agy-<name>` alias (for example `agy-luis`).

## Account boundary

- Profile-local credentials: `antigravity-oauth-token` (under `.gemini/antigravity-cli/` inside `{runtimeRoot}`).
- Launch env: `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, `ANTIGRAVITY_CREDENTIAL_SCOPE={profileId}`. Host `HOME`, `XDG_CONFIG_HOME`, and `DBUS_SESSION_BUS_ADDRESS` are preserved.
- Prepended args: `--gemini_dir {runtimeRoot}/.gemini`.
- Cleared env: `GEMINI_API_KEY`, `AGY_ADC_AUTH`.
- Logout scope: profile.
- Concurrency: multiple writers allowed (`singletonScope: none`).

## Shared normal state

Shared root: `%USERPROFILE%\.gemini\antigravity-cli` (Windows), `~/.gemini/antigravity-cli` (macOS/Linux).

- Shared: `settings.json`, `plugins/`, `skills/`.
- Sessions: `conversations/`, `brain/`, `history.jsonl`.
- Runtime-local state (not shared): caches, logs, crashes, daemon sockets, and `conversation_summaries.db*`.
- Shared MCP servers: on interactive Bash launches (and via `nini-agents mcp sync`), `$MULTICLI_HOME/.shared/mcp.json` (falling back read-only to `~/.claude.json`) plus the nearest ancestor `.mcp.json` project file are merged into `{runtimeRoot}/.gemini/config/mcp_config.json`. Streamable HTTP entries map to `url`, legacy `sse` entries are skipped with a sanitized warning, manual entries are preserved, and repository directories are never modified.

## Known limitations

- Windows and macOS remain unsupported under `fileOverlay` until a verified file-based keyring bypass exists on those platforms.
- Do not place `GEMINI_API_KEY` or `AGY_ADC_AUTH` inside shared config files; it would apply across profiles.

## Support

| Windows | macOS | Linux |
|---|---|---|
| unsupported (Windows Credential Manager file fallback not verified) | unsupported (macOS Keychain file fallback not verified) | supported (file overlay via `--gemini_dir` and `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`) |
