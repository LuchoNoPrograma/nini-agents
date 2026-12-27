#!/usr/bin/env bats

load helpers/common

setup() {
  setup_scratch
  export USERPROFILE="$HOME"
  export APPDATA="$HOME/AppData/Roaming"
  export LOCALAPPDATA="$HOME/AppData/Local"
  mkdir -p "$MULTICLI_TOOLS_DIR/fixture"
  cat > "$MULTICLI_TOOLS_DIR/fixture/adapter.json" <<'JSON'
{
  "schemaVersion": 2,
  "id": "fixture",
  "displayName": "Fixture CLI",
  "kind": "cli",
  "binary": {
    "windows": ["fixture.exe"],
    "macos": ["fixture"],
    "linux": ["fixture"]
  },
  "isolation": {
    "strategy": "accountOverlay",
    "mode": "foreground",
    "env": { "FIXTURE_HOME": "{runtimeRoot}" },
    "clearEnv": []
  },
  "account": {
    "mechanism": "fileOverlay",
    "credentialFiles": ["auth.json"],
    "credentialPrecedence": ["auth.json"],
    "logoutScope": "profile"
  },
  "normalState": {
    "root": {
      "windows": "%USERPROFILE%\\.fixture",
      "macos": "$HOME/.fixture",
      "linux": "$HOME/.fixture"
    },
    "sharedPaths": ["config.toml", "agents"],
    "sessionPaths": ["sessions", "history.jsonl"],
    "filePaths": ["config.toml", "history.jsonl"],
    "unsafePaths": []
  },
  "concurrency": {
    "level": "multiWriter",
    "singletonScope": "none"
  },
  "support": {
    "windows": { "level": "supported", "reason": "Fixture only." },
    "macos": { "level": "supported", "reason": "Fixture only." },
    "linux": { "level": "supported", "reason": "Fixture only." }
  },
  "install": "https://example.test/install",
  "versionCommand": ["--version"]
}
JSON
  mkdir -p "$MULTICLI_TOOLS_DIR/legacycli"
  cat > "$MULTICLI_TOOLS_DIR/legacycli/adapter.json" <<'JSON'
{"id":"legacycli","displayName":"Legacy CLI","kind":"cli","binary":{"windows":["legacy.exe"],"macos":["legacy"],"linux":["legacy"]},"isolation":{"strategy":"env","env":{"LEGACY_HOME":"{profileDir}"}},"share":{"systemHome":"$HOME/.legacy","linkable":["config.toml"],"neverLink":["auth.json"]},"session":{"portable":true,"paths":["sessions"],"credentials":["auth.json"]},"status":"legacy-test"}
JSON
}

teardown() {
  teardown_scratch
}

make_junction() {
  local target="$1" link="$2"
  if command -v cygpath >/dev/null 2>&1 && command -v powershell.exe >/dev/null 2>&1; then
    local target_win link_win
    target_win="$(cygpath -w "$target")"
    link_win="$(cygpath -w "$link")"
    powershell.exe -NoProfile -Command "New-Item -ItemType Junction -Path '$link_win' -Target '$target_win' | Out-Null" >/dev/null
  else
    ln -s "$target" "$link"
  fi
  [ -e "$link" ]
}

@test "new rejects a traversal tool id before touching paths outside MULTICLI_HOME" {
  cp "$MULTICLI_TOOLS_DIR/fixture/adapter.json" "$MULTICLI_SCRATCH/adapter.json"

  run multicli new ../victim --no-seed

  [ "$status" -eq 1 ]
  [[ "$output" == *"Tool id '..' invalid"* ]]
  [ ! -e "$MULTICLI_SCRATCH/victim" ]
}

@test "matrix: delete refuses a junctioned tool directory that resolves outside MULTICLI_HOME (+2 related)" {
  # Case 1: delete refuses a junctioned tool directory that resolves outside MULTICLI_HOME
  local outside_root="$MULTICLI_SCRATCH/outside-fixture"
  mkdir -p "$outside_root/account-a"
  printf 'outside-data\n' > "$outside_root/account-a/keep.txt"
  make_junction "$outside_root" "$MULTICLI_HOME/fixture" || skip "host cannot create a directory link"

  run bash -c 'printf "y\n" | "$1" delete fixture/account-a' _ "$MULTICLI_BIN"

  [ "$status" -eq 1 ]
  [[ "$output" == *"outside MULTICLI_HOME"* ]]
  [ -f "$outside_root/account-a/keep.txt" ]
  [ "$(tr -d '\r' < "$outside_root/account-a/keep.txt")" = "outside-data" ]

  run multicli delete fixture/account-a --confirm fixture/account-a --json

  [ "$status" -eq 6 ]
  printf '%s' "$output" | jq -e '
    (.ok | not) and .command == "delete" and
    .error.code == "operation_failed" and
    .error.details.state == "not_applied"
  ' >/dev/null
  [ -f "$outside_root/account-a/keep.txt" ]

  teardown
  setup

  # Case 2: rename refuses a junctioned tool directory that resolves outside MULTICLI_HOME
  local outside_root="$MULTICLI_SCRATCH/outside-fixture"
  mkdir -p "$outside_root/account-a"
  printf 'outside-data\n' > "$outside_root/account-a/keep.txt"
  make_junction "$outside_root" "$MULTICLI_HOME/fixture" || skip "host cannot create a directory link"

  run multicli rename fixture/account-a fixture/account-b

  [ "$status" -eq 1 ]
  [[ "$output" == *"outside MULTICLI_HOME"* ]]
  [ -d "$outside_root/account-a" ]
  [ ! -e "$outside_root/account-b" ]
  [ "$(tr -d '\r' < "$outside_root/account-a/keep.txt")" = "outside-data" ]

  teardown
  setup

  # Case 3: export refuses a junctioned tool directory that resolves outside MULTICLI_HOME
  local outside_root="$MULTICLI_SCRATCH/outside-fixture"
  local archive="$MULTICLI_SCRATCH/escape.tar.gz"
  mkdir -p "$outside_root/account-a"
  printf 'outside-data\n' > "$outside_root/account-a/keep.txt"
  make_junction "$outside_root" "$MULTICLI_HOME/fixture" || skip "host cannot create a directory link"

  run multicli export fixture/account-a "$archive"

  [ "$status" -eq 1 ]
  [[ "$output" == *"outside MULTICLI_HOME"* ]]
  [ ! -e "$archive" ]
  [ "$(tr -d '\r' < "$outside_root/account-a/keep.txt")" = "outside-data" ]
}

@test "matrix: template save refuses legacy whole-root copies before token files can travel (+1 related)" {
  # Case 1: template save refuses legacy whole-root copies before token files can travel
  local legacy="$MULTICLI_HOME/fixture/legacy"
  mkdir -p "$legacy"
  printf 'model = "gpt-5"\n' > "$legacy/config.toml"
  printf '{"access_token":"tok"}\n' > "$legacy/mcp-oauth-tokens.json"
  printf '{"refresh_token":"tok"}\n' > "$legacy/a2a-oauth-tokens.json"

  run multicli template save fixture/legacy tpl

  [ "$status" -eq 1 ]
  [[ "$output" == *"legacy profile transfer is disabled"* ]]
  [[ "$output" == *"nini-agents migrate fixture/legacy"* ]]
  [ ! -e "$MULTICLI_HOME/.templates/tpl" ]

  teardown
  setup

  # Case 2: export refuses legacy whole-root copies before token files can travel
  local legacy="$MULTICLI_HOME/fixture/legacy"
  local archive="$MULTICLI_SCRATCH/legacy.tar.gz"
  mkdir -p "$legacy"
  printf 'model = "gpt-5"\n' > "$legacy/config.toml"
  printf '{"access_token":"tok"}\n' > "$legacy/mcp-oauth-tokens.json"
  printf '{"refresh_token":"tok"}\n' > "$legacy/a2a-oauth-tokens.json"

  run multicli export fixture/legacy "$archive"

  [ "$status" -eq 1 ]
  [[ "$output" == *"legacy profile transfer is disabled"* ]]
  [[ "$output" == *"nini-agents migrate fixture/legacy"* ]]
  [ ! -e "$archive" ]
}

@test "matrix: new --from refuses legacy template application before old templates can recreate credentials (+1 related)" {
  # Case 1: new --from refuses legacy template application before old templates can recreate credentials
  local template_dir="$MULTICLI_HOME/.templates/tpl"
  mkdir -p "$template_dir"
  printf 'model = "gpt-5"\n' > "$template_dir/config.toml"
  printf '{"access_token":"tok"}\n' > "$template_dir/auth.json"

  run multicli new legacycli/work --from tpl

  [ "$status" -eq 1 ]
  [[ "$output" == *"legacy template application is disabled"* ]]
  [[ "$output" == *"template 'tpl'"* ]]
  [ ! -e "$MULTICLI_HOME/legacycli/work" ]

  teardown
  setup

  # Case 2: clone refuses legacy whole-root copies before tokens can travel
  local source="$MULTICLI_HOME/legacycli/source"
  mkdir -p "$source"
  printf 'model = "gpt-5"\n' > "$source/config.toml"
  printf '{"access_token":"tok"}\n' > "$source/mcp-oauth-tokens.json"

  run multicli clone legacycli/source legacycli/dest

  [ "$status" -eq 1 ]
  [[ "$output" == *"legacy profile transfer is disabled"* ]]
  [[ "$output" == *"nini-agents migrate legacycli/source"* ]]
  [ ! -e "$MULTICLI_HOME/legacycli/dest" ]
}

@test "isolated clone refuses nested directory links inside allowlisted paths" {
  run multicli new fixture/source --isolated --no-seed
  [ "$status" -eq 0 ]

  local source="$MULTICLI_HOME/fixture/source"
  local outside_root="$MULTICLI_SCRATCH/outside-clone-target"
  local nested_link="$source/sessions/shared-target"
  mkdir -p "$source/sessions" "$outside_root"
  printf 'source-config\n' > "$source/config.toml"
  printf 'source-history\n' > "$source/history.jsonl"
  printf 'outside-clone-data\n' > "$outside_root/keep.txt"
  make_junction "$outside_root" "$nested_link" || skip "host cannot create a directory link"

  run multicli clone fixture/source fixture/dest

  [ "$status" -eq 1 ]
  [[ "$output" == *"reparse point"* || "$output" == *"symlink"* ]]
  [ ! -e "$MULTICLI_HOME/fixture/dest" ]
  [ ! -e "$MULTICLI_HOME/fixture/dest/sessions/shared-target" ]
  [ "$(tr -d '\r' < "$outside_root/keep.txt")" = "outside-clone-data" ]
}

@test "import refuses legacy whole-root archives before tokens can travel" {
  local archive_root="$MULTICLI_SCRATCH/legacy-archive"
  local archive="$MULTICLI_SCRATCH/legacy.zip"
  mkdir -p "$archive_root"
  printf 'model = "gpt-5"\n' > "$archive_root/config.toml"
  printf '{"access_token":"tok"}\n' > "$archive_root/auth.json"
  python3 - "$archive_root" "$archive" <<'PY'
import pathlib
import sys
import zipfile

root = pathlib.Path(sys.argv[1])
with zipfile.ZipFile(sys.argv[2], "w") as archive:
    for path in sorted(root.iterdir()):
        archive.write(path, path.name)
PY

  run multicli import "$archive" legacycli/work

  [ "$status" -eq 1 ]
  [[ "$output" == *"legacy profile transfer is disabled"* ]]
  [[ "$output" == *"nini-agents migrate legacycli/work"* ]]
  [ ! -e "$MULTICLI_HOME/legacycli/work" ]
}

@test "rename repoints runtime links that target the old profile directory" {
  local old_dir="$MULTICLI_HOME/fixture/account-a"
  local new_dir="$MULTICLI_HOME/fixture/account-b"
  local outside="$MULTICLI_SCRATCH/shared-plugins"
  mkdir -p "$old_dir/auth" "$old_dir/.runtime/.fixture/config/skills" "$outside"
  printf '{"access_token":"tok"}\n' > "$old_dir/auth/auth.json"
  ln -s "$old_dir/auth/auth.json" "$old_dir/.runtime/.fixture/auth.json"
  ln -s "$old_dir/.runtime/.fixture/config/skills" "$old_dir/.runtime/.fixture/skills"
  ln -s "$outside" "$old_dir/.runtime/.fixture/plugins"

  run multicli rename fixture/account-a fixture/account-b

  [ "$status" -eq 0 ]
  [ "$(readlink "$new_dir/.runtime/.fixture/auth.json")" = "$new_dir/auth/auth.json" ]
  [ "$(readlink "$new_dir/.runtime/.fixture/skills")" = "$new_dir/.runtime/.fixture/config/skills" ]
  [ "$(readlink "$new_dir/.runtime/.fixture/plugins")" = "$outside" ]
  [ "$(cat "$new_dir/.runtime/.fixture/auth.json")" = '{"access_token":"tok"}' ]
}
