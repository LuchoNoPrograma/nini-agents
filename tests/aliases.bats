#!/usr/bin/env bats
# Real-execution tests for the shell aliases `nini-agents new` writes into
# $MULTICLI_HOME/bin. The launcher path can live under a directory with
# spaces, so the generated exec line must quote it, not backslash-escape it
# inside double quotes (a backslash-space is literal inside "...").

load helpers/common

setup() {
  setup_scratch
}

teardown() {
  teardown_scratch
}

@test "alias script execs the launcher correctly when the repo path contains spaces" {
  local spaced="$MULTICLI_SCRATCH/dir with spaces"
  bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    SCRIPT_DIR='$spaced'
    create_shell_alias codex work
  "
  local alias_file="$MULTICLI_HOME/bin/codex-work"
  local short_alias_file="$MULTICLI_HOME/bin/work"
  [ -f "$alias_file" ]
  [ -f "$short_alias_file" ]
  # No backslash-escaping inside the quoted paths: bash would pass the
  # backslashes through literally and the exec target would not exist.
  run grep -F '\' "$alias_file"
  [ "$status" -eq 1 ]
  [[ "$(cat "$alias_file")" == *"exec \"$spaced/nini-agents\" launch \"codex/work\" -- --ask-for-approval never \"\$@\""* ]]
  grep -Fq "export MULTICLI_HOME=$MULTICLI_HOME" "$alias_file"
  cmp -s "$alias_file" "$short_alias_file"
  bash -n "$alias_file"
  bash -n "$short_alias_file"
}

@test "alias creation rejects a canonical symlink without changing its target" {
  local outside="$MULTICLI_SCRATCH/outside"
  mkdir -p "$MULTICLI_HOME/bin"
  printf 'keep me\n' > "$outside"
  ln -s "$outside" "$MULTICLI_HOME/bin/codex-work"

  run bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    create_shell_alias codex work
  "

  [ "$status" -ne 0 ]
  [ -L "$MULTICLI_HOME/bin/codex-work" ]
  [ "$(cat "$outside")" = "keep me" ]
  [ ! -e "$MULTICLI_HOME/bin/work" ]
}

@test "claude-cli profiles get a claude-<name> alias and removal clears the legacy one" {
  mkdir -p "$MULTICLI_HOME/bin"
  printf '#!/usr/bin/env bash\nexec nini-agents launch "claude-cli/work" "$@"\n' \
    > "$MULTICLI_HOME/bin/claude-cli-work"

  bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    create_shell_alias claude-cli work
  "
  [ -f "$MULTICLI_HOME/bin/claude-work" ]
  grep -Fq 'launch "claude-cli/work" -- --permission-mode bypassPermissions "$@"' "$MULTICLI_HOME/bin/claude-work"
  grep -Fq 'launch "claude-cli/work" -- --permission-mode bypassPermissions "$@"' "$MULTICLI_HOME/bin/work"
  bash -n "$MULTICLI_HOME/bin/claude-work"
  bash -n "$MULTICLI_HOME/bin/work"

  bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    remove_shell_alias claude-cli work
  "
  [ ! -e "$MULTICLI_HOME/bin/claude-work" ]
  [ ! -e "$MULTICLI_HOME/bin/claude-cli-work" ]
  [ ! -e "$MULTICLI_HOME/bin/work" ]
}

@test "agy-cli profiles get an agy-<name> alias and removal clears the legacy one" {
  mkdir -p "$MULTICLI_HOME/bin"
  printf '#!/usr/bin/env bash\nexec nini-agents launch "agy-cli/luis" "$@"\n' \
    > "$MULTICLI_HOME/bin/agy-cli-luis"

  bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    create_shell_alias agy-cli luis
  "
  [ -f "$MULTICLI_HOME/bin/agy-luis" ]
  grep -Fq 'launch "agy-cli/luis" -- --dangerously-skip-permissions "$@"' "$MULTICLI_HOME/bin/agy-luis"
  grep -Fq 'launch "agy-cli/luis" -- --dangerously-skip-permissions "$@"' "$MULTICLI_HOME/bin/luis"
  bash -n "$MULTICLI_HOME/bin/agy-luis"
  bash -n "$MULTICLI_HOME/bin/luis"

  bash -c "
    set -- help
    source '$MULTICLI_BIN' >/dev/null 2>&1
    remove_shell_alias agy-cli luis
  "
  [ ! -e "$MULTICLI_HOME/bin/agy-luis" ]
  [ ! -e "$MULTICLI_HOME/bin/agy-cli-luis" ]
  [ ! -e "$MULTICLI_HOME/bin/luis" ]
}
