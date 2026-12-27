# gemini-cli: Gemini CLI

**Account boundary:** `fileOverlay`: OAuth and account files are profile-local; settings, skills, and history are shared normal state.

Gemini CLI honors `GEMINI_CLI_HOME` to relocate its `.gemini/` tree. The adapter points it at a per-profile runtime view where only the declared credential files belong to the profile.

## Install

```bash
npm i -g @google/gemini-cli
```

Binary discovery: `%APPDATA%\npm\gemini.cmd` (Windows), `/usr/local/bin/gemini` (macOS), `$HOME/.npm-global/bin/gemini` (Linux), then `gemini` on PATH.

## Quickstart

```bash
nini-agents new gemini-cli/work
nini-agents launch gemini-cli/work      # sign in on first run; OAuth files stay profile-local
nini-agents new gemini-cli/personal
nini-agents launch gemini-cli/personal
```

Conversations are shared normal state, so `nini-agents continue` is not needed between schema-v2 profiles (it remains available for legacy profiles).

## Account boundary

- Profile-local credentials: `oauth_creds.json`, `google_accounts.json`, `mcp-oauth-tokens.json`, `a2a-oauth-tokens.json`.
- Credential precedence: `oauth_creds.json`, then `google_accounts.json`.
- Launch env: `GEMINI_CLI_HOME={runtimeRoot}`.
- Logout scope: profile.

## Shared normal state

Shared root: `%USERPROFILE%\.gemini` (Windows), `~/.gemini` (macOS/Linux).

- Config: `settings.json`, `trustedFolders.json`, `installation_id`, `keybindings.json`, `policy_integrity.json`, `projects.json`, `commands/`, `skills/`, `policies/`, `agents/`, `acknowledgments/`.
- Sessions: `history/`, `tmp/`.
- Shared MCP servers: on interactive Bash launches (and via `nini-agents mcp sync`), `$MULTICLI_HOME/.shared/mcp.json` (falling back read-only to `~/.claude.json`) is merged strictly under `mcpServers` in `~/.gemini/settings.json` while preserving all other user settings. Streamable HTTP servers are translated to `httpUrl`. When launching inside a repository with `.mcp.json`, the profile's `{runtimeRoot}/.gemini/settings.json` receives the merged global + project servers without modifying `~/.gemini/settings.json` or the repository tree.

## Known limitations

- The OAuth overlay is a file overlay over `GEMINI_CLI_HOME`; declared credential files stay profile-local while settings, skills, and history are shared.

## Support

| Windows | macOS | Linux |
|---|---|---|
| supported (file overlay) | supported | supported |
