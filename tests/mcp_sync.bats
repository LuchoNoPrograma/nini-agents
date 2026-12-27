#!/usr/bin/env bats

load helpers/common

setup() {
  setup_scratch
  export USERPROFILE="$HOME"
  export APPDATA="$HOME/AppData/Roaming"
  export LOCALAPPDATA="$HOME/AppData/Local"
  export MULTICLI_PLATFORM="linux"
  export MULTICLI_TOOLS_DIR="$MULTICLI_REPO_ROOT/ai-tools"
  export MULTICLI_OVERRIDE_BINARY="$MULTICLI_SCRATCH/capture-child"
  export CAPTURE_OUTPUT="$MULTICLI_SCRATCH/capture.json"
  cat > "$MULTICLI_OVERRIDE_BINARY" <<'PROBE'
#!/usr/bin/env bash
set -euo pipefail
jq -n \
  --arg db "${POSTGRES_MCP_CONNECTION_STRING:-}" \
  --arg hdr "${NINI_MCP_HDR_1:-}" \
  '{db:$db,hdr:$hdr,args:$ARGS.positional}' \
  --args -- "$@" > "$CAPTURE_OUTPUT"
PROBE
  chmod +x "$MULTICLI_OVERRIDE_BINARY"
}

teardown() {
  unset MULTICLI_PLATFORM MULTICLI_OVERRIDE_BINARY CAPTURE_OUTPUT MULTICLI_MCP_SOURCE
  teardown_scratch
}

@test "mcp sync projects shared source across Claude, Codex, Antigravity, and Gemini without leaking secrets" {
  mkdir -p "$MULTICLI_HOME/.shared" "$HOME/.codex" "$HOME/.gemini/config"
  cat > "$MULTICLI_HOME/.shared/mcp.json" <<'JSON'
{
  "mcpServers": {
    "local-tool": {
      "type": "stdio",
      "command": "npx",
      "args": ["-y", "demo-tool"],
      "env": { "API_SECRET": "super-secret-value-123" }
    },
    "remote-http": {
      "type": "http",
      "url": "https://mcp.example.test/stream",
      "headers": { "Authorization": "Bearer top-secret-token" }
    },
    "legacy-sse": {
      "type": "sse",
      "url": "https://sse.example.test/secret-path"
    }
  }
}
JSON

  # Pre-existing native configs with user settings and manual MCPs that must be preserved.
  cat > "$HOME/.claude.json" <<'JSON'
{"oauthAccount":{"emailAddress":"user@example.test"},"mcpServers":{"manual-claude":{"command":"keep-me"}}}
JSON
  cat > "$HOME/.codex/config.toml" <<'TOML'
# User Codex config comment
model = "gpt-5"

[projects."/work/demo"]
trust_level = "trusted"

[mcp_servers.manual-codex]
command = "my-manual-codex"
TOML
  : > "$HOME/.gemini/config/mcp_config.json"
  cat > "$HOME/.gemini/settings.json" <<'JSON'
{"security":{"auth":{"selectedType":"oauth-personal"}},"theme":"Default","mcpServers":{"manual-gemini":{"command":"keep-gemini"}}}
JSON

  run multicli new agy-cli/igo --no-seed
  [ "$status" -eq 0 ]
  run multicli launch agy-cli/igo
  [ "$status" -eq 0 ]

  run multicli mcp sync
  [ "$status" -eq 0 ] || printf '%s\n' "$output" >&3
  [[ "$output" == *"Skipping legacy SSE MCP server 'legacy-sse' for agy-cli"* ]]
  [[ "$output" != *"super-secret-value-123"* ]]
  [[ "$output" != *"top-secret-token"* ]]
  [[ "$output" != *"secret-path"* ]]

  # 1. Claude global preserved account + manual server + synced shared servers
  run jq -e '
    .oauthAccount.emailAddress == "user@example.test"
    and .mcpServers["manual-claude"].command == "keep-me"
    and .mcpServers["local-tool"].command == "npx"
    and .mcpServers["remote-http"].url == "https://mcp.example.test/stream"
  ' "$HOME/.claude.json"
  [ "$status" -eq 0 ]

  # 2. Codex config.toml preserved comment, model, projects, manual server + added managed servers
  grep -Fq '# User Codex config comment' "$HOME/.codex/config.toml"
  run python3 - "$HOME/.codex/config.toml" <<'PY'
import sys, tomllib
data = tomllib.loads(open(sys.argv[1], encoding="utf-8").read())
assert data["model"] == "gpt-5"
assert data["projects"]["/work/demo"]["trust_level"] == "trusted"
assert data["mcp_servers"]["manual-codex"]["command"] == "my-manual-codex"
assert data["mcp_servers"]["local-tool"]["command"] == "npx"
assert data["mcp_servers"]["local-tool"]["args"] == ["-y", "demo-tool"]
assert data["mcp_servers"]["local-tool"]["env"]["API_SECRET"] == "super-secret-value-123"
assert data["mcp_servers"]["remote-http"]["url"] == "https://mcp.example.test/stream"
assert data["mcp_servers"]["remote-http"]["http_headers"]["Authorization"] == "Bearer top-secret-token"
PY
  [ "$status" -eq 0 ]

  # 3. Antigravity global + profile mcp_config.json uses url for HTTP and skips legacy SSE
  for cfg in "$HOME/.gemini/config/mcp_config.json" "$MULTICLI_HOME/agy-cli/igo/.runtime/.gemini/config/mcp_config.json"; do
    run jq -e '
      .mcpServers["local-tool"].command == "npx"
      and .mcpServers["local-tool"].args == ["-y", "demo-tool"]
      and .mcpServers["local-tool"].env.API_SECRET == "super-secret-value-123"
      and .mcpServers["remote-http"].url == "https://mcp.example.test/stream"
      and .mcpServers["remote-http"].headers.Authorization == "Bearer top-secret-token"
      and (.mcpServers | has("legacy-sse") | not)
    ' "$cfg"
    [ "$status" -eq 0 ]
  done

  # 4. Gemini CLI settings.json preserves security & theme, uses httpUrl for Streamable HTTP
  run jq -e '
    .security.auth.selectedType == "oauth-personal"
    and .theme == "Default"
    and .mcpServers["manual-gemini"].command == "keep-gemini"
    and .mcpServers["local-tool"].command == "npx"
    and .mcpServers["remote-http"].httpUrl == "https://mcp.example.test/stream"
    and (.mcpServers["remote-http"] | has("url") | not)
    and .mcpServers["legacy-sse"].url == "https://sse.example.test/secret-path"
  ' "$HOME/.gemini/settings.json"
  [ "$status" -eq 0 ]
}

@test "agy-cli and gemini-cli launches merge nearest project .mcp.json without dirtying repo or global configs" {
  mkdir -p "$MULTICLI_HOME/.shared" "$HOME/.gemini/config"
  cat > "$MULTICLI_HOME/.shared/mcp.json" <<'JSON'
{
  "mcpServers": {
    "global-srv": { "type": "http", "url": "https://global.example.test/mcp" }
  }
}
JSON
  cat > "$HOME/.gemini/settings.json" <<'JSON'
{"security":{"auth":{"selectedType":"oauth-personal"}}}
JSON

  local repo_a="$MULTICLI_SCRATCH/repo-a"
  local repo_b="$MULTICLI_SCRATCH/repo-b"
  mkdir -p "$repo_a/sub/dir" "$repo_b"
  cat > "$repo_a/.mcp.json" <<'JSON'
{
  "mcpServers": {
    "posgrado-db": {
      "type": "stdio",
      "command": "npx",
      "args": ["-y", "pg-mcp"],
      "env": { "POSTGRES_MCP_CONNECTION_STRING": "postgres://user:pass@localhost/db" }
    },
    "codebase-memory-mcp": {
      "type": "stdio",
      "command": "codebase-memory-mcp",
      "args": []
    },
    "proj-http": {
      "type": "http",
      "url": "https://proj.example.test/mcp"
    }
  }
}
JSON

  run multicli new agy-cli/igo --no-seed
  [ "$status" -eq 0 ]
  run multicli new gemini-cli/work --no-seed
  [ "$status" -eq 0 ]

  # Launch agy-cli from nested directory inside repo-a
  (cd "$repo_a/sub/dir" && "$MULTICLI_BIN" launch agy-cli/igo) >/dev/null
  local agy_cfg="$MULTICLI_HOME/agy-cli/igo/.runtime/.gemini/config/mcp_config.json"
  run jq -e '
    .mcpServers["global-srv"].url == "https://global.example.test/mcp"
    and .mcpServers["posgrado-db"].command == "npx"
    and .mcpServers["codebase-memory-mcp"].command == "codebase-memory-mcp"
    and .mcpServers["proj-http"].url == "https://proj.example.test/mcp"
  ' "$agy_cfg"
  [ "$status" -eq 0 ]
  # Repo and global remain clean
  [ ! -e "$repo_a/.gemini" ]
  [ ! -e "$repo_a/.agents" ]
  [ ! -e "$HOME/.gemini/config/mcp_config.json" ]

  # Add a manual server to agy profile, then launch in repo-b (no .mcp.json):
  # old project MCPs must be pruned, global + manual must remain.
  jq '.mcpServers["manual-agy"] = {"command":"keep-agy"}' "$agy_cfg" > "$agy_cfg.tmp"
  mv "$agy_cfg.tmp" "$agy_cfg"
  (cd "$repo_b" && "$MULTICLI_BIN" launch agy-cli/igo) >/dev/null
  run jq -e '
    .mcpServers["global-srv"].url == "https://global.example.test/mcp"
    and .mcpServers["manual-agy"].command == "keep-agy"
    and (.mcpServers | has("posgrado-db") | not)
    and (.mcpServers | has("codebase-memory-mcp") | not)
  ' "$agy_cfg"
  [ "$status" -eq 0 ]

  # Launch gemini-cli inside repo-a: runtime .gemini/settings.json gets global + project with httpUrl,
  # while ~/.gemini/settings.json gets global ONLY and repo-a gets no .gemini folder.
  (cd "$repo_a/sub/dir" && "$MULTICLI_BIN" launch gemini-cli/work) >/dev/null
  local gem_runtime="$MULTICLI_HOME/gemini-cli/work/.runtime/.gemini/settings.json"
  run jq -e '
    .security.auth.selectedType == "oauth-personal"
    and .mcpServers["global-srv"].httpUrl == "https://global.example.test/mcp"
    and .mcpServers["posgrado-db"].command == "npx"
    and .mcpServers["proj-http"].httpUrl == "https://proj.example.test/mcp"
  ' "$gem_runtime"
  [ "$status" -eq 0 ]
  run jq -e '
    .security.auth.selectedType == "oauth-personal"
    and .mcpServers["global-srv"].httpUrl == "https://global.example.test/mcp"
    and (.mcpServers | has("posgrado-db") | not)
  ' "$HOME/.gemini/settings.json"
  [ "$status" -eq 0 ]
  [ ! -e "$repo_a/.gemini" ]
}

@test "codex project .mcp.json passes env secrets and HTTP headers via child env rather than argv" {
  local repo="$MULTICLI_SCRATCH/repo-codex"
  mkdir -p "$repo"
  cat > "$repo/.mcp.json" <<'JSON'
{
  "mcpServers": {
    "posgrado-db": {
      "type": "stdio",
      "command": "npx",
      "args": ["-y", "pg-mcp"],
      "env": { "POSTGRES_MCP_CONNECTION_STRING": "postgres://secret-user:secret-pass@localhost/db" }
    },
    "remote-api": {
      "type": "http",
      "url": "https://api.example.test/mcp",
      "headers": { "Authorization": "Bearer secret-hdr-token" }
    }
  }
}
JSON

  run multicli new codex/work --no-seed
  [ "$status" -eq 0 ]

  (cd "$repo" && "$MULTICLI_BIN" launch codex/work) >/dev/null

  # Secrets must be delivered via child env, NOT embedded in argv.
  [ "$(jq -r '.db' "$CAPTURE_OUTPUT")" = "postgres://secret-user:secret-pass@localhost/db" ]
  [ "$(jq -r '.hdr' "$CAPTURE_OUTPUT")" = "Bearer secret-hdr-token" ]
  run jq -e '(.args | join(" ")) | (contains("secret-pass") | not) and (contains("secret-hdr-token") | not)' "$CAPTURE_OUTPUT"
  [ "$status" -eq 0 ]
  run jq -e '
    (.args | index("mcp_servers.posgrado-db.env_vars=[\"POSTGRES_MCP_CONNECTION_STRING\"]")) != null
    and (.args | index("mcp_servers.remote-api.env_http_headers={\"Authorization\" = \"NINI_MCP_HDR_1\"}")) != null
  ' "$CAPTURE_OUTPUT"
  [ "$status" -eq 0 ]
}

@test "mcp bootstrap consolidates existing Claude and Codex MCPs without printing secret values" {
  mkdir -p "$HOME/.codex"
  cat > "$HOME/.claude.json" <<'JSON'
{"mcpServers":{"idea":{"type":"http","url":"http://127.0.0.1:64342/sse-or-http"}}}
JSON
  cat > "$HOME/.codex/config.toml" <<'TOML'
[mcp_servers.chatgpt-web]
command = "chatgpt-web-mcp"

[mcp_servers.chatgpt-web.env]
SECRET_COOKIE = "do-not-print-me"
TOML

  run multicli mcp bootstrap --no-profiles
  [ "$status" -eq 0 ] || printf '%s\n' "$output" >&3
  [[ "$output" != *"do-not-print-me"* ]]
  [[ "$output" != *"127.0.0.1"* ]]
  run jq -e '(.servers | sort) == ["chatgpt-web", "idea"]' <<< "$output"
  [ "$status" -eq 0 ]
  run jq -e '
    .mcpServers["idea"].url == "http://127.0.0.1:64342/sse-or-http"
    and .mcpServers["chatgpt-web"].command == "chatgpt-web-mcp"
    and .mcpServers["chatgpt-web"].env.SECRET_COOKIE == "do-not-print-me"
  ' "$MULTICLI_HOME/.shared/mcp.json"
  [ "$status" -eq 0 ]
}

@test "machine exec skips launch-time MCP sync so stdout and stderr stay clean" {
  mkdir -p "$MULTICLI_HOME/.shared"
  cat > "$MULTICLI_HOME/.shared/mcp.json" <<'JSON'
{
  "mcpServers": {
    "legacy-sse": { "type": "sse", "url": "https://sse.example.test/mcp" }
  }
}
JSON

  run multicli new agy-cli/igo --no-seed
  [ "$status" -eq 0 ]

  run multicli exec agy-cli/igo -- -p /usage --output-format json
  [ "$status" -eq 0 ] || printf '%s\n' "$output" >&3
  [ -z "$output" ]
  [ ! -e "$MULTICLI_HOME/agy-cli/igo/.runtime/.gemini/config/mcp_config.json" ]
}

