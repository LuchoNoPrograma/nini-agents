# claude-cli: Claude Code

**Account boundary:** `fileOverlay`: the subscription credential `.credentials.json` is profile-local; everything else declared in `adapter.json` is shared normal state.

Claude Code reads its config tree from `CLAUDE_CONFIG_DIR`. The adapter points it at a per-profile runtime view where only the credential file belongs to the profile and every declared ordinary path links back to the native shared root.

## Install

```bash
npm i -g @anthropic-ai/claude-code
```

Binary discovery: `%APPDATA%\npm\claude.cmd` (Windows), `/usr/local/bin/claude` (macOS), `$HOME/.npm-global/bin/claude` (Linux), then `claude` on PATH.

## Quickstart

```bash
nini-agents new claude-cli/work
nini-agents launch claude-cli/work       # /login on first run; credentials stay profile-local
nini-agents new claude-cli/personal
nini-agents launch claude-cli/personal
```

Conversations are shared normal state, so `nini-agents continue` is not needed between schema-v2 profiles (it remains available for legacy profiles).

## Account boundary

- Profile-local credentials: `.credentials.json` (the sole entry in the declared precedence chain).
- Launch env: `CLAUDE_CONFIG_DIR={runtimeRoot}`.
- Logout scope: profile.

## One-year token

A profile can use a token from `claude setup-token` instead of its `/login`. Save it as `<profile>/.oauth-token` (mode 600). Launches and `exec` then export it as `CLAUDE_CODE_OAUTH_TOKEN`; without the file the stored login is used.

- A `CLAUDE_CODE_OAUTH_TOKEN` inherited from the calling shell is always dropped.
- `auth`, `doctor`, `login`, `logout` and `setup-token` never receive it, so they keep acting on the stored login.
- `list --json` reports `hasAuthFile: true` for a profile that has the token file.
- An invalid file or a symlink is ignored with a warning.
- Clones, exports and templates do not carry it; `move` rejects a profile that has one.

## Shared normal state

Shared root: `%USERPROFILE%\.claude` (Windows), `~/.claude` (macOS/Linux).

- Config: `CLAUDE.md`, `settings.json`, `keybindings.json`, `remote-settings.json`, `stats-cache.json`, `themes/`, `rules/`, `skills/`, `commands/`, `output-styles/`, `agents/`, `workflows/`, `agent-memory/`, `plugins/`.
- Sessions: `projects/`, `history.jsonl`.
- Ordinary state: `file-history/`, `plans/`, `debug/`, `paste-cache/`, `image-cache/`, `session-env/`, `tasks/`, `shell-snapshots/`, `feedback-bundles/`.
- Profile-local runtime state: `.claude.json` (account, onboarding and per-project settings) and `backups/` (its backups) stay inside each profile's runtime and survive overlay rebuilds. `backups/` is not shared: a shared directory would offer one account's `.claude.json` backup to another profile.
- Shared MCP servers: on interactive Bash launches (and via `nini-agents mcp sync`), the unified source `$MULTICLI_HOME/.shared/mcp.json` (falling back read-only to `~/.claude.json`) plus per-project `mcpServers` from `~/.claude.json` for already-opened projects are merged into the profile's `.claude.json`. Managed entries are tracked separately so manual profile-only servers, account data, and onboarding fields remain untouched.

## Known limitations

- The one-year token is applied by the Bash launcher only; the PowerShell launcher does not read `.oauth-token` yet.
- Shared MCP servers are merged by the Bash launcher only; the PowerShell launcher does not copy them yet.
- Do not put `ANTHROPIC_API_KEY` or other auth environment into the shared `settings.json`: it would apply to every profile at once.
- macOS subscription OAuth lives in a fixed Keychain context, so same-user profiles can overwrite each other's login. This adapter supports API-key profiles there; subscription OAuth is unsupported because this adapter does not provide a separate macOS login/Keychain session.

## Support

| Windows | macOS | Linux |
|---|---|---|
| supported (file overlay) | supported for API-key profiles only; subscription OAuth is unsupported | supported (file overlay) |
