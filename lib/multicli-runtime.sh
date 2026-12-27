#!/usr/bin/env bash
# multicli-runtime.sh -- schema-v2 accountOverlay runtime for nini-agents.
#
# Builds the per-profile runtime view: declared credential files stay
# profile-local under <profile>/auth, declared shared/session state is linked
# from the adapter's native root, and the launch environment is expanded from
# adapter placeholders. Sourced by nini-agents after lib/adapter-validation.sh;
# relies on the launcher's abort/warn/platform/resolve_path_token and the jq
# helpers below.

# jq helpers. The trailing `|| true` is load-bearing: the launcher runs with
# `set -euo pipefail`, so a jq failure (e.g. a missing .profile.json) would
# otherwise fail the caller's assignment and kill the shell silently instead
# of reaching the guard that prints an actionable message.
runtime_json_str() {
  jq -r "$1 // empty" "$2" 2>/dev/null | tr -d '\r' || true
}

runtime_json_arr() {
  jq -r "$1 // [] | .[]?" "$2" 2>/dev/null | tr -d '\r' || true
}

runtime_contract_is_preloaded() {
  [ -n "${ADAPTER_LAUNCH_MANIFEST:-}" ] && [ "$ADAPTER_LAUNCH_MANIFEST" = "$1" ]
}

# Full adapter validation remains available to doctor and mutation commands.
# Launch-time joins independently reject unsafe relative paths so removing the
# exhaustive validator from the hot path cannot turn traversal into a write.
runtime_assert_safe_relative() {
  local relative="$1" label="$2"
  is_safe_adapter_path "$relative" || abort "Adapter '${ADAPTER_LAUNCH_TOOL:-${TOOL:-unknown}}' has unsafe $label path '$relative'."
}

# Absolute native shared-state root for the current platform, tokens expanded.
runtime_platform_root() {
  local manifest="$1" key root
  key="$(platform)"
  if runtime_contract_is_preloaded "$manifest"; then
    root="$ADAPTER_LAUNCH_ROOT_RAW"
  else
    root="$(runtime_json_str ".normalState.root.$key" "$manifest")"
  fi
  resolve_path_token "$root"
}

# Stable per-profile identity written at profile creation; empty when the
# profile predates schema-v2.
runtime_profile_id() {
  local profile_dir="$1"
  runtime_json_str '.profileId' "$profile_dir/.profile.json"
}

# Random UUID using the best source the host offers (uuidgen, /proc,
# PowerShell, /dev/urandom last).
runtime_new_profile_id() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
    return
  fi
  if [ -r /proc/sys/kernel/random/uuid ]; then
    tr -d '\r\n' < /proc/sys/kernel/random/uuid
    return
  fi
  if command -v powershell.exe >/dev/null 2>&1; then
    powershell.exe -NoProfile -Command '[guid]::NewGuid().ToString()' 2>/dev/null | tr -d '\r\n'
    return
  fi
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n' | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)\(.\{12\}\)$/\1-\2-\3-\4-\5/'
}

# Write .profile.json atomically (temp + rename) with a fresh profileId.
runtime_write_profile_metadata() {
  local manifest="$1" profile_dir="$2" profile_id tmp
  profile_id="$(runtime_new_profile_id)"
  tmp="$profile_dir/.profile.json.tmp"
  jq -n \
    --arg adapter_id "$(runtime_json_str '.id' "$manifest")" \
    --arg profile_id "$profile_id" \
    '{schemaVersion:2,adapterId:$adapter_id,profileId:$profile_id,mode:"accountOverlay"}' > "$tmp"
  mv -f "$tmp" "$profile_dir/.profile.json"
}

# Create the schema-v2 skeleton: empty profile-local placeholder files for
# every declared credential, plus fresh metadata. Existing content is kept.
runtime_initialize_profile() {
  local manifest="$1" profile_dir="$2" relative credential_path
  mkdir -p "$profile_dir/auth"
  while IFS= read -r relative; do
    [ -z "$relative" ] && continue
    runtime_assert_safe_relative "$relative" "credential"
    credential_path="$profile_dir/auth/$relative"
    mkdir -p "$(dirname "$credential_path")"
    [ -e "$credential_path" ] || : > "$credential_path"
  done < <(runtime_json_arr '.account.credentialFiles' "$manifest")
  runtime_write_profile_metadata "$manifest" "$profile_dir"
}

# True when the adapter declares $2 as a file (not a directory) in
# normalState.filePaths.
runtime_is_file_path() {
  local manifest="$1" relative="$2" declared
  if runtime_contract_is_preloaded "$manifest"; then
    for declared in "${ADAPTER_LAUNCH_FILE_PATHS[@]}"; do
      [ "$declared" = "$relative" ] && return 0
    done
    return 1
  fi
  while IFS= read -r declared; do
    [ "$declared" = "$relative" ] && return 0
  done < <(runtime_json_arr '.normalState.filePaths' "$manifest")
  return 1
}

# True when a declared normal-state path is accessed directly below the native
# shared root. Direct paths are migrated and transferable according to their
# shared/session class, but never materialized inside the runtime overlay.
runtime_is_direct_path() {
  local manifest="$1" relative="$2" declared
  if runtime_contract_is_preloaded "$manifest"; then
    for declared in "${ADAPTER_LAUNCH_DIRECT_PATHS[@]}"; do
      [ "$declared" = "$relative" ] && return 0
    done
    return 1
  fi
  while IFS= read -r declared; do
    [ "$declared" = "$relative" ] && return 0
  done < <(runtime_json_arr '.normalState.directPaths' "$manifest")
  return 1
}

# Create the shared-root source for a declared path when missing: a file for
# declared file paths, a directory otherwise.
runtime_ensure_state_source() {
  local manifest="$1" shared_root="$2" relative="$3" source parent
  runtime_assert_safe_relative "$relative" "shared state"
  source="$shared_root/$relative"
  parent="$(dirname "$source")"
  mkdir -p "$parent"
  if [ -e "$source" ]; then return; fi
  if runtime_is_file_path "$manifest" "$relative"; then
    : > "$source"
  else
    mkdir -p "$source"
  fi
}

runtime_is_windows_shell() {
  case "$(uname -s 2>/dev/null || echo unknown)" in
    MINGW*|MSYS*|CYGWIN*|Windows*) return 0 ;;
    *) return 1 ;;
  esac
}

# Absolute backing root for adapter-declared credential state shared by every
# profile. ProfileDir is <MULTICLI_HOME>/<adapter>/<profile>, so two parent
# directories recover the configured profile store without consulting a
# mutable global during tests or module reuse.
runtime_shared_credential_root() {
  local manifest="$1" profile_dir="$2" store_root relative_root adapter_id
  if runtime_contract_is_preloaded "$manifest"; then
    relative_root="$ADAPTER_LAUNCH_SHARED_CREDENTIAL_ROOT"
    adapter_id="$ADAPTER_LAUNCH_ID"
  else
    relative_root="$(runtime_json_str '.sharedCredentialState.root' "$manifest")"
    adapter_id="$(runtime_json_str '.id' "$manifest")"
  fi
  [ -n "$relative_root" ] || return 1
  runtime_assert_safe_relative "$relative_root" "shared credential root"
  case "${relative_root//\\//}" in
    ".shared/$adapter_id/"*) ;;
    *) abort "Adapter '$adapter_id' shared credential root must stay below '.shared/$adapter_id/'." ;;
  esac
  store_root="$(dirname "$(dirname "$profile_dir")")"
  printf '%s/%s\n' "$store_root" "${relative_root//\\//}"
}

# Preserve mkdir's native filesystem diagnostic instead of collapsing every
# failure into an incorrect path-type error. The private umask also closes the
# brief permission window before the caller applies its explicit mode.
runtime_try_private_mkdir() {
  local path="$1"
  RUNTIME_MKDIR_ERROR=""
  if RUNTIME_MKDIR_ERROR="$(umask 077; LC_ALL=C mkdir "$path" 2>&1)"; then
    return 0
  fi
  return 1
}

runtime_abort_mkdir_failure() {
  local label="$1" path="$2" detail="${RUNTIME_MKDIR_ERROR:-mkdir failed without diagnostic output}"
  abort "Cannot create $label '$path'. Filesystem error: $detail. Check free disk space and inodes (df -h and df -i), parent directory permissions, and read-only filesystem status, then retry."
}

# Create one relative directory tree without ever following a symlink below
# Base. Existing directories are accepted; every other existing type fails
# closed. New private store directories are owner-only on POSIX.
runtime_ensure_owned_directory() {
  local base="$1" relative="${2//\\//}" label="$3" current component
  local components=()
  current="$base"
  IFS='/' read -r -a components <<< "$relative"
  for component in "${components[@]}"; do
    [ -n "$component" ] && [ "$component" != . ] || continue
    current="$current/$component"
    [ ! -L "$current" ] || abort "Refusing to initialize $label: shared credential store component '$current' is a link."
    if [ -e "$current" ]; then
      [ -d "$current" ] || abort "Refusing to initialize $label: shared credential store component '$current' is not a directory."
      continue
    fi
    runtime_try_private_mkdir "$current" || {
      [ ! -L "$current" ] || abort "Refusing to initialize $label: shared credential store component '$current' is a link."
      if [ ! -d "$current" ]; then
        [ ! -e "$current" ] || abort "Refusing to initialize $label: shared credential store component '$current' is not a directory."
        runtime_abort_mkdir_failure "shared credential store directory" "$current"
      fi
    }
    runtime_is_windows_shell || chmod 700 "$current" 2>/dev/null || true
  done
}

runtime_ensure_shared_credential_sources_locked() {
  local manifest="$1" profile_dir="$2" shared_credential_root="$3"
  local store_root relative_root path kind source parent relative_parent tmp link_count
  store_root="$(dirname "$(dirname "$profile_dir")")"
  if runtime_contract_is_preloaded "$manifest"; then
    relative_root="$ADAPTER_LAUNCH_SHARED_CREDENTIAL_ROOT"
  else
    relative_root="$(runtime_json_str '.sharedCredentialState.root' "$manifest")"
  fi
  runtime_assert_safe_relative "$relative_root" "shared credential root"
  runtime_ensure_owned_directory "$store_root" "$relative_root" "shared credential store"

  local paths=() kinds=() index
  if runtime_contract_is_preloaded "$manifest"; then
    paths=("${ADAPTER_LAUNCH_SHARED_CREDENTIAL_PATHS[@]}")
    kinds=("${ADAPTER_LAUNCH_SHARED_CREDENTIAL_KINDS[@]}")
  else
    while IFS=$'\t' read -r path kind; do
      paths+=("$path"); kinds+=("$kind")
    done < <(jq -r '.sharedCredentialState.entries[]? | [.path, .kind] | @tsv' "$manifest" 2>/dev/null | tr -d '\r')
  fi
  for ((index = 0; index < ${#paths[@]}; index++)); do
    path="${paths[$index]}"; kind="${kinds[$index]}"
    [ -n "$path" ] || continue
    runtime_assert_safe_relative "$path" "shared credential"
    source="$shared_credential_root/$path"
    relative_parent="$(dirname "$path")"
    [ "$relative_parent" = . ] || runtime_ensure_owned_directory "$shared_credential_root" "$relative_parent" "shared credential entry"
    case "$kind" in
      directory)
        runtime_ensure_owned_directory "$shared_credential_root" "$path" "shared credential entry"
        ;;
      jsonObjectFile)
        [ ! -L "$source" ] || abort "Refusing to initialize shared credential file '$source': links are not allowed in the backing store."
        if [ -e "$source" ]; then
          [ -f "$source" ] || abort "Refusing to initialize shared credential file '$source': expected a regular file."
          if ! runtime_is_windows_shell; then
            link_count="$(stat -c '%h' "$source" 2>/dev/null || stat -f '%l' "$source" 2>/dev/null || printf '1')"
            [ "$link_count" -le 1 ] || abort "Refusing to initialize shared credential file '$source': unexpected hardlinks detected."
          fi
          continue
        fi
        parent="$(dirname "$source")"
        tmp="$parent/.shared-credential.${BASHPID:-$$}.tmp"
        [ ! -e "$tmp" ] && [ ! -L "$tmp" ] || abort "Refusing to replace existing shared credential staging file '$tmp'."
        (set -C; umask 077; printf '{}\n' > "$tmp") 2>/dev/null || abort "Cannot initialize shared credential file '$source'."
        mv "$tmp" "$source" || abort "Cannot activate shared credential file '$source'."
        runtime_is_windows_shell || chmod 600 "$source" 2>/dev/null || true
        ;;
      *) abort "Unsupported shared credential entry kind '$kind'." ;;
    esac
  done
}

# Serialize first-use initialization across different profiles of the same
# adapter. Profile runtime locks alone are insufficient because account-a and
# account-b have different lock directories but share this backing store.
runtime_ensure_shared_credential_sources() {
  local manifest="$1" profile_dir="$2" shared_credential_root="$3"
  local store_root adapter_id lock_parent lock_dir owner attempts=0
  store_root="$(dirname "$(dirname "$profile_dir")")"
  if runtime_contract_is_preloaded "$manifest"; then
    adapter_id="$ADAPTER_LAUNCH_ID"
  else
    adapter_id="$(runtime_json_str '.id' "$manifest")"
  fi
  lock_parent="$store_root/.shared"
  runtime_ensure_owned_directory "$store_root" '.shared' "shared credential store"
  lock_dir="$lock_parent/.init-$adapter_id.lock"
  while ! runtime_try_private_mkdir "$lock_dir"; do
    [ ! -L "$lock_dir" ] || abort "Refusing to initialize shared credentials: '$lock_dir' is a link."
    if [ ! -d "$lock_dir" ]; then
      [ ! -e "$lock_dir" ] || abort "Refusing to initialize shared credentials: '$lock_dir' is not a directory."
      case "$RUNTIME_MKDIR_ERROR" in
        *"File exists"*) continue ;;
        *) runtime_abort_mkdir_failure "shared credential initialization lock" "$lock_dir" ;;
      esac
    fi
    owner=""
    if [ -f "$lock_dir/pid" ]; then
      owner="$(tr -dc '0-9' < "$lock_dir/pid" 2>/dev/null || true)"
    fi
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
      rm -f "$lock_dir/pid" 2>/dev/null || true
      rmdir "$lock_dir" 2>/dev/null || true
      continue
    fi
    attempts=$((attempts + 1))
    [ "$attempts" -lt 600 ] || abort "Timed out waiting for shared credential initialization lock '$lock_dir'."
    sleep 0.05
  done
  runtime_is_windows_shell || chmod 700 "$lock_dir" 2>/dev/null || true
  printf '%s\n' "${BASHPID:-$$}" > "$lock_dir/pid"
  (
    trap 'rm -f "$lock_dir/pid" 2>/dev/null || true; rmdir "$lock_dir" 2>/dev/null || true' EXIT
    runtime_ensure_shared_credential_sources_locked "$manifest" "$profile_dir" "$shared_credential_root"
  )
}

# Link one path into the overlay: symlink on POSIX, junction (directories) or
# hardlink (files) on Windows. No copy fallback: a copied credential or state
# file would silently diverge from the shared root, so failure aborts.
runtime_link_path() {
  local source="$1" destination="$2" label="$3" parent source_win destination_win
  parent="$(dirname "$destination")"
  mkdir -p "$parent"
  if ! runtime_is_windows_shell; then
    ln -s "$source" "$destination" 2>/dev/null || abort "Cannot link $label '$destination' to '$source'. Link support is required; no copy fallback is allowed."
    return
  fi

  source_win="$(cygpath -w "$source")"
  destination_win="$(cygpath -w "$destination")"
  if [ -d "$source" ]; then
    powershell.exe -NoProfile -Command "New-Item -ItemType Junction -Path '$destination_win' -Target '$source_win' | Out-Null" >/dev/null 2>&1 || \
      abort "Cannot create directory junction for $label '$destination'."
    return
  fi
  powershell.exe -NoProfile -Command "New-Item -ItemType HardLink -Path '$destination_win' -Target '$source_win' | Out-Null" >/dev/null 2>&1 || \
    abort "Cannot create file link for $label '$destination'. Both paths must be on one volume."
}

runtime_remove_overlay() {
  local manifest="$1" runtime_root="$2"
  [ -e "$runtime_root" ] || return 0
  # Remove every link (POSIX symlink, MSYS junction/hardlink dir) without
  # traversing it before recursing; rm -rf must never cross into shared state.
  find "$runtime_root" -mindepth 1 -type l -delete 2>/dev/null || true
  rm -rf "$runtime_root"
}

runtime_entry_owner() {
  stat -c '%U:%G' "$1" 2>/dev/null || stat -f '%Su:%Sg' "$1" 2>/dev/null || printf 'unknown\n'
}

# Verify that every runtime directory we need to move or remove during a full
# overlay rebuild is writable BEFORE moving any profile-local state out of
# $old_root. Otherwise a single foreign-owned directory (e.g. a root-owned
# .mozilla directory) aborts mid-rebuild after earlier files were already moved
# into the staging dir, risking loss when the next launch cleans stale staging.
runtime_preflight_carry_profile_state() {
  local old_root="$1" staging="$2" prefix="$3" manifest_file="$4" dir entry name rel owner
  runtime_is_windows_shell && return 0
  dir="$old_root${prefix:+/$prefix}"
  if [ ! -w "$dir" ]; then
    owner="$(runtime_entry_owner "$dir")"
    runtime_remove_overlay "" "$staging"
    abort "Cannot rebuild overlay: runtime directory '$dir' is not writable (owner: $owner). Fix its ownership or remove it, then retry."
  fi
  for entry in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ ! -L "$entry" ] || continue
    name="$(basename "$entry")"
    rel="${prefix:+$prefix/}$name"
    [ "$rel" != .runtime-manifest ] || continue
    if grep -qxF "$rel" "$manifest_file"; then
      if [ -d "$entry" ] && [ ! -w "$entry" ]; then
        owner="$(runtime_entry_owner "$entry")"
        runtime_remove_overlay "" "$staging"
        abort "Cannot rebuild overlay: runtime directory '$entry' is not writable (owner: $owner). Fix its ownership or remove it, then retry."
      fi
      continue
    fi
    if [ -e "$staging/$rel" ] || [ -L "$staging/$rel" ]; then
      [ -d "$entry" ] && [ -d "$staging/$rel" ] && [ ! -L "$staging/$rel" ] || continue
      runtime_preflight_carry_profile_state "$old_root" "$staging" "$rel" "$manifest_file"
      continue
    fi
    if [ -d "$entry" ] && [ ! -w "$entry" ]; then
      owner="$(runtime_entry_owner "$entry")"
      runtime_remove_overlay "" "$staging"
      abort "Cannot rebuild overlay: runtime path '$entry' is not writable (owner: $owner). Fix its ownership or remove it, then retry."
    fi
  done
}

# Move profile-local files the child wrote into the runtime (Claude's
# .claude.json, session caches) from the old overlay into the staging tree, so
# a rebuild never discards them. Links and manifest-declared paths are
# regenerated by the build; directories present on both sides are merged.
runtime_carry_profile_state() {
  local old_root="$1" staging="$2" prefix="$3" manifest_file="$4" entry name rel
  for entry in "$old_root"/${prefix:+$prefix/}* "$old_root"/${prefix:+$prefix/}.[!.]* "$old_root"/${prefix:+$prefix/}..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ ! -L "$entry" ] || continue
    name="$(basename "$entry")"
    rel="${prefix:+$prefix/}$name"
    [ "$rel" != .runtime-manifest ] || continue
    ! grep -qxF "$rel" "$manifest_file" || continue
    if [ -e "$staging/$rel" ] || [ -L "$staging/$rel" ]; then
      [ -d "$entry" ] && [ -d "$staging/$rel" ] && [ ! -L "$staging/$rel" ] || continue
      runtime_carry_profile_state "$old_root" "$staging" "$rel" "$manifest_file"
      continue
    fi
    mv "$entry" "$staging/$rel" || abort "Cannot preserve profile runtime state '$rel' while rebuilding the overlay."
  done
}

# Link every entry of the jq array at $4 from the shared root into the staging
# tree, creating missing sources first.
runtime_link_state_list() {
  local manifest="$1" shared_root="$2" staging="$3" jq_path="$4" relative
  local paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    case "$jq_path" in
      .normalState.sharedPaths) paths=("${ADAPTER_LAUNCH_SHARED_PATHS[@]}") ;;
      .normalState.sessionPaths) paths=("${ADAPTER_LAUNCH_SESSION_PATHS[@]}") ;;
      *) abort "Unsupported preloaded runtime path list '$jq_path'." ;;
    esac
  else
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr "$jq_path" "$manifest")
  fi
  for relative in "${paths[@]}"; do
    [ -z "$relative" ] && continue
    runtime_assert_safe_relative "$relative" "shared state"
    runtime_is_direct_path "$manifest" "$relative" && continue
    runtime_ensure_state_source "$manifest" "$shared_root" "$relative"
    runtime_link_path "$shared_root/$relative" "$staging/$relative" "shared state"
  done
}

# agy treats an empty file as malformed JSON. Keep the schema-v2 placeholder
# in auth/ but let agy create its runtime token on first login. The normal
# reconciliation path picks it up after launch or on the next exec.
runtime_is_empty_agy_token() {
  local manifest="$1" relative="$2" path="$3"
  [ "$relative" = antigravity-oauth-token ] && [ ! -s "$path" ] || return 1
  if runtime_contract_is_preloaded "$manifest"; then
    [ "$ADAPTER_LAUNCH_ID" = agy-cli ] || return 1
  else
    [ "$(runtime_json_str '.id' "$manifest")" = agy-cli ] || return 1
  fi
  [ "$(platform)" = linux ] && [ -f "$path" ] && [ ! -L "$path" ]
}

# Link the profile's own auth/<rel> files into the staging tree -- the only
# overlay entries that are profile-local.
runtime_link_credentials() {
  local manifest="$1" profile_dir="$2" staging="$3" relative auth_path
  local paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    paths=("${ADAPTER_LAUNCH_CREDENTIAL_PATHS[@]}")
  else
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr '.account.credentialFiles' "$manifest")
  fi
  for relative in "${paths[@]}"; do
    [ -z "$relative" ] && continue
    runtime_assert_safe_relative "$relative" "credential"
    auth_path="$profile_dir/auth/$relative"
    mkdir -p "$(dirname "$auth_path")"
    [ -e "$auth_path" ] || : > "$auth_path"
    runtime_is_empty_agy_token "$manifest" "$relative" "$auth_path" && continue
    runtime_link_path "$auth_path" "$staging/$relative" "profile credential"
  done
}

runtime_link_shared_credentials() {
  local manifest="$1" shared_credential_root="$2" staging="$3" relative
  local paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    paths=("${ADAPTER_LAUNCH_SHARED_CREDENTIAL_PATHS[@]}")
  else
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr '.sharedCredentialState.entries // [] | map(.path)' "$manifest")
  fi
  for relative in "${paths[@]}"; do
    [ -n "$relative" ] || continue
    runtime_assert_safe_relative "$relative" "shared credential"
    runtime_link_path "$shared_credential_root/$relative" "$staging/$relative" "shared credential state"
  done
}

runtime_is_shared_credential_path() {
  local manifest="$1" relative="$2" declared
  if runtime_contract_is_preloaded "$manifest"; then
    for declared in "${ADAPTER_LAUNCH_SHARED_CREDENTIAL_PATHS[@]}"; do
      [ "$declared" = "$relative" ] && return 0
    done
    return 1
  fi
  while IFS= read -r declared; do
    [ "$declared" = "$relative" ] && return 0
  done < <(runtime_json_arr '.sharedCredentialState.entries // [] | map(.path)' "$manifest")
  return 1
}

runtime_is_credential_path() {
  local manifest="$1" relative="$2" declared
  if runtime_contract_is_preloaded "$manifest"; then
    for declared in "${ADAPTER_LAUNCH_CREDENTIAL_PATHS[@]}"; do
      [ "$declared" = "$relative" ] && return 0
    done
    return 1
  fi
  while IFS= read -r declared; do
    [ "$declared" = "$relative" ] && return 0
  done < <(runtime_json_arr '.account.credentialFiles' "$manifest")
  return 1
}

runtime_expected_manifest() {
  local manifest="$1" state_subdir relative
  local shared_paths=() session_paths=() credential_paths=() shared_credential_paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    state_subdir="$ADAPTER_LAUNCH_STATE_SUBDIR"
    shared_paths=("${ADAPTER_LAUNCH_SHARED_PATHS[@]}")
    session_paths=("${ADAPTER_LAUNCH_SESSION_PATHS[@]}")
    credential_paths=("${ADAPTER_LAUNCH_CREDENTIAL_PATHS[@]}")
    shared_credential_paths=("${ADAPTER_LAUNCH_SHARED_CREDENTIAL_PATHS[@]}")
  else
    state_subdir="$(runtime_json_str '.normalState.runtimeSubdir' "$manifest")"
    while IFS= read -r relative; do [ -n "$relative" ] && shared_paths+=("$relative"); done < <(runtime_json_arr '.normalState.sharedPaths' "$manifest")
    while IFS= read -r relative; do [ -n "$relative" ] && session_paths+=("$relative"); done < <(runtime_json_arr '.normalState.sessionPaths' "$manifest")
    while IFS= read -r relative; do [ -n "$relative" ] && credential_paths+=("$relative"); done < <(runtime_json_arr '.account.credentialFiles' "$manifest")
    while IFS= read -r relative; do [ -n "$relative" ] && shared_credential_paths+=("$relative"); done < <(runtime_json_arr '.sharedCredentialState.entries // [] | map(.path)' "$manifest")
  fi
  [ -z "$state_subdir" ] || runtime_assert_safe_relative "$state_subdir" "runtime subdirectory"
  if [ -n "$state_subdir" ]; then
    for relative in "${shared_paths[@]}"; do runtime_assert_safe_relative "$relative" "shared state"; runtime_is_direct_path "$manifest" "$relative" || printf '%s/%s\n' "$state_subdir" "$relative"; done
    for relative in "${session_paths[@]}"; do runtime_assert_safe_relative "$relative" "session state"; runtime_is_direct_path "$manifest" "$relative" || printf '%s/%s\n' "$state_subdir" "$relative"; done
    for relative in "${credential_paths[@]}"; do runtime_assert_safe_relative "$relative" "credential"; printf '%s/%s\n' "$state_subdir" "$relative"; done
    for relative in "${shared_credential_paths[@]}"; do runtime_assert_safe_relative "$relative" "shared credential"; printf '%s/%s\n' "$state_subdir" "$relative"; done
    return
  fi
  for relative in "${shared_paths[@]}"; do runtime_assert_safe_relative "$relative" "shared state"; runtime_is_direct_path "$manifest" "$relative" || printf '%s\n' "$relative"; done
  for relative in "${session_paths[@]}"; do runtime_assert_safe_relative "$relative" "session state"; runtime_is_direct_path "$manifest" "$relative" || printf '%s\n' "$relative"; done
  for relative in "${credential_paths[@]}"; do runtime_assert_safe_relative "$relative" "credential"; printf '%s\n' "$relative"; done
  for relative in "${shared_credential_paths[@]}"; do runtime_assert_safe_relative "$relative" "shared credential"; printf '%s\n' "$relative"; done
}

runtime_overlay_is_current() {
  local manifest="$1" runtime_root="$2" expected actual relative declared expected_source
  local profile_dir shared_root shared_credential_root state_subdir parent
  [ ! -L "$runtime_root" ] || return 1
  [ -f "$runtime_root/.runtime-manifest" ] || return 1
  [ ! -L "$runtime_root/.runtime-manifest" ] || return 1
  expected="$(runtime_expected_manifest "$manifest")"
  actual="$(tr -d '\r' < "$runtime_root/.runtime-manifest")"
  [ "$actual" = "$expected" ] || return 1
  profile_dir="$(dirname "$runtime_root")"
  shared_root="$(runtime_platform_root "$manifest")"
  shared_credential_root="$(runtime_shared_credential_root "$manifest" "$profile_dir" 2>/dev/null || true)"
  if runtime_contract_is_preloaded "$manifest"; then
    state_subdir="$ADAPTER_LAUNCH_STATE_SUBDIR"
  else
    state_subdir="$(runtime_json_str '.normalState.runtimeSubdir' "$manifest")"
  fi
  while IFS= read -r relative; do
    [ -z "$relative" ] && continue
    declared="$relative"
    [ -z "$state_subdir" ] || declared="${relative#${state_subdir}/}"
    if runtime_is_credential_path "$manifest" "$declared"; then
      expected_source="$profile_dir/auth/$declared"
      if runtime_is_empty_agy_token "$manifest" "$declared" "$expected_source"; then
        [ ! -L "$profile_dir/auth" ] && [ "$(runtime_file_link_count "$expected_source")" = 1 ] || return 1
        # agy will create a file here. Never accept a redirected parent.
        parent="$relative"
        while [[ "$parent" = */* ]]; do
          parent="${parent%/*}"
          [ -d "$runtime_root/$parent" ] && [ ! -L "$runtime_root/$parent" ] || return 1
        done
        [ ! -e "$runtime_root/$relative" ] && [ ! -L "$runtime_root/$relative" ] || return 1
        continue
      fi
    elif [ -n "$shared_credential_root" ] && runtime_is_shared_credential_path "$manifest" "$declared"; then
      expected_source="$shared_credential_root/$declared"
      [ ! -L "$expected_source" ] || return 1
    else
      expected_source="$shared_root/$declared"
    fi
    [ -e "$runtime_root/$relative" ] || [ -L "$runtime_root/$relative" ] || return 1
    [ -e "$expected_source" ] || [ -L "$expected_source" ] || return 1
    [ "$runtime_root/$relative" -ef "$expected_source" ] || return 1
  done <<< "$expected"
}

# Run one profile-runtime mutation while holding the same lock used by overlay
# builds. The child CLI never inherits this lock: it is acquired only for the
# short reconciliation/build transaction so concurrent launches can proceed.
runtime_with_profile_lock() {
  local profile_dir="$1" operation="$2" callback="$3"; shift 3
  local lock_dir="$profile_dir/.runtime.lock" owner attempts=0
  while ! runtime_try_private_mkdir "$lock_dir"; do
    [ ! -L "$lock_dir" ] || abort "Refusing to $operation: '$lock_dir' is a symlink."
    if [ ! -d "$lock_dir" ]; then
      [ ! -e "$lock_dir" ] || abort "Refusing to $operation: '$lock_dir' is not a directory."
      case "$RUNTIME_MKDIR_ERROR" in
        *"File exists"*) continue ;;
        *) runtime_abort_mkdir_failure "profile runtime lock for $operation" "$lock_dir" ;;
      esac
    fi
    owner="$(tr -dc '0-9' < "$lock_dir/pid" 2>/dev/null || true)"
    if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then
      rm -f "$lock_dir/pid" 2>/dev/null || true
      rmdir "$lock_dir" 2>/dev/null || true
      continue
    fi
    attempts=$((attempts + 1))
    [ "$attempts" -lt 600 ] || abort "Timed out waiting for profile runtime lock '$lock_dir'. Close a stuck nini-agents launch and retry."
    sleep 0.05
  done
  runtime_is_windows_shell || chmod 700 "$lock_dir" 2>/dev/null || true
  printf '%s\n' "${BASHPID:-$$}" > "$lock_dir/pid"
  (
    trap 'rm -f "$lock_dir/pid" 2>/dev/null || true; rmdir "$lock_dir" 2>/dev/null || true' EXIT
    "$callback" "$@"
  )
}

runtime_file_link_count() {
  stat -c '%h' "$1" 2>/dev/null || stat -f '%l' "$1" 2>/dev/null || printf '1\n'
}

# True only for an intact overlay layout generated from the current adapter.
# A changed adapter legitimately causes a rebuild; an intact manifest lets us
# distinguish a credential atomically replaced by the child from stale state.
runtime_overlay_manifest_matches() {
  local manifest="$1" runtime_root="$2" expected actual
  [ ! -L "$runtime_root" ] || return 1
  [ -d "$runtime_root" ] || return 1
  [ -f "$runtime_root/.runtime-manifest" ] || return 1
  [ ! -L "$runtime_root/.runtime-manifest" ] || return 1
  expected="$(runtime_expected_manifest "$manifest")"
  actual="$(tr -d '\r' < "$runtime_root/.runtime-manifest")"
  [ "$actual" = "$expected" ]
}

# Reconcile adapter-declared profile credentials after a foreground child (or
# before rebuilding a warm overlay left behind by process-replacing `exec`).
# Codex writes auth.json with temp+rename, which replaces the runtime link. A
# regular single-link replacement is promoted into <profile>/auth and the
# managed link is restored. Unexpected links, directories, and POSIX hardlinks
# fail closed without overwriting profile credentials.
runtime_reconcile_profile_credentials_locked() {
  local manifest="$1" profile_dir="$2" phase="$3" child_status="${4:-0}"
  local runtime_root="$profile_dir/.runtime" state_subdir relative relative_parent runtime_relative runtime_path
  local auth_root="$profile_dir/auth" auth_path link_count expected actual tmp
  [ ! -L "$runtime_root" ] || abort "Refusing to reconcile profile credentials: runtime root '$runtime_root' is a link."
  [ -d "$runtime_root" ] || abort "Refusing to reconcile profile credentials: runtime root '$runtime_root' is not a directory."
  [ -f "$runtime_root/.runtime-manifest" ] && [ ! -L "$runtime_root/.runtime-manifest" ] || \
    abort "Refusing to reconcile profile credentials: runtime manifest is missing or linked."
  expected="$(runtime_expected_manifest "$manifest")"
  actual="$(tr -d '\r' < "$runtime_root/.runtime-manifest")"
  [ "$actual" = "$expected" ] || abort "Refusing to reconcile profile credentials: runtime manifest does not match the adapter."
  [ ! -L "$auth_root" ] && [ -d "$auth_root" ] || \
    abort "Refusing to reconcile profile credentials: auth root '$auth_root' is missing or linked."
  if runtime_contract_is_preloaded "$manifest"; then
    state_subdir="$ADAPTER_LAUNCH_STATE_SUBDIR"
  else
    state_subdir="$(runtime_json_str '.normalState.runtimeSubdir' "$manifest")"
  fi
  [ -z "$state_subdir" ] || runtime_assert_safe_relative "$state_subdir" "runtime subdirectory"

  local paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    paths=("${ADAPTER_LAUNCH_CREDENTIAL_PATHS[@]}")
  else
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr '.account.credentialFiles' "$manifest")
  fi
  for relative in "${paths[@]}"; do
    [ -n "$relative" ] || continue
    runtime_assert_safe_relative "$relative" "credential"
    relative_parent="$(dirname "$relative")"
    [ "$relative_parent" = . ] || runtime_ensure_owned_directory "$auth_root" "$relative_parent" "profile credential"
    auth_path="$auth_root/$relative"
    [ ! -L "$auth_path" ] || abort "Refusing to reconcile credential path $relative: the profile backing file is a link."
    [ -f "$auth_path" ] || abort "Refusing to reconcile credential path $relative: the profile backing file is not regular."
    if ! runtime_is_windows_shell; then
      link_count="$(runtime_file_link_count "$auth_path")"
      [ "$link_count" -le 1 ] || abort "Refusing to reconcile credential path $relative: the profile backing file has unexpected hardlinks."
    fi
    runtime_relative="$relative"
    [ -z "$state_subdir" ] || runtime_relative="$state_subdir/$relative"
    relative_parent="$(dirname "$runtime_relative")"
    [ "$relative_parent" = . ] || runtime_ensure_owned_directory "$runtime_root" "$relative_parent" "runtime credential"
    runtime_path="$runtime_root/$runtime_relative"
    if [ -L "$runtime_path" ]; then
      [ "$runtime_path" -ef "$auth_path" ] || abort "Refusing to reconcile credential path $relative: credential path $relative is an unexpected link."
      # Older overlays linked the empty placeholder. Retire only that link
      # under the profile lock, after checking its target and parents.
      if runtime_is_empty_agy_token "$manifest" "$relative" "$auth_path"; then
        unlink "$runtime_path" || abort "Cannot unlink the empty runtime placeholder for $relative."
      fi
      continue
    fi
    if [ -e "$runtime_path" ]; then
      [ -f "$runtime_path" ] || abort "Refusing to reconcile credential path $relative: the runtime entry is not a regular file."
      if [ "$runtime_path" -ef "$auth_path" ]; then
        continue
      fi
      if ! runtime_is_windows_shell; then
        link_count="$(runtime_file_link_count "$runtime_path")"
        [ "$link_count" -le 1 ] || abort "Refusing to reconcile credential path $relative: the runtime replacement has unexpected hardlinks."
      fi
      if runtime_is_empty_agy_token "$manifest" "$relative" "$runtime_path" && [ -s "$auth_path" ]; then
        abort "Refusing to replace a saved credential with an empty runtime file for $relative."
      fi
      mv -f "$runtime_path" "$auth_path" || abort "Cannot persist updated credential path $relative."
      runtime_is_windows_shell || chmod 600 "$auth_path" 2>/dev/null || true
      runtime_is_empty_agy_token "$manifest" "$relative" "$auth_path" && continue
      runtime_link_path "$auth_path" "$runtime_path" "profile credential"
      continue
    fi
    [ "$phase" = post ] || continue
    runtime_is_empty_agy_token "$manifest" "$relative" "$auth_path" && continue
    if [ "$child_status" -eq 0 ]; then
      tmp="$(dirname "$auth_path")/.credential-logout.${BASHPID:-$$}.tmp"
      [ ! -e "$tmp" ] && [ ! -L "$tmp" ] || abort "Refusing to replace existing credential staging file '$tmp'."
      (set -C; umask 077; : > "$tmp") 2>/dev/null || abort "Cannot stage logged-out credential path $relative."
      mv -f "$tmp" "$auth_path" || abort "Cannot persist logged-out credential path $relative."
      runtime_is_windows_shell || chmod 600 "$auth_path" 2>/dev/null || true
      runtime_is_empty_agy_token "$manifest" "$relative" "$auth_path" && continue
    fi
    runtime_link_path "$auth_path" "$runtime_path" "profile credential"
  done
}

# Reconcile adapter-declared shared/session filePaths that a child replaced
# atomically with temp+rename (e.g. agy rewriting settings.json). Promotes a
# safe regular single-link replacement back into the shared root and restores
# the managed link so subsequent launches reuse the overlay without rebuilding
# and without discarding the child's saved file.
runtime_reconcile_shared_files_locked() {
  local manifest="$1" profile_dir="$2"
  local runtime_root="$profile_dir/.runtime" shared_root state_subdir
  local relative relative_parent runtime_relative runtime_path shared_path link_count
  [ ! -L "$runtime_root" ] && [ -d "$runtime_root" ] || return 0
  shared_root="$(runtime_platform_root "$manifest")"
  [ -n "$shared_root" ] || return 0
  if runtime_contract_is_preloaded "$manifest"; then
    state_subdir="$ADAPTER_LAUNCH_STATE_SUBDIR"
  else
    state_subdir="$(runtime_json_str '.normalState.runtimeSubdir' "$manifest")"
  fi
  [ -z "$state_subdir" ] || runtime_assert_safe_relative "$state_subdir" "runtime subdirectory"

  local paths=()
  if runtime_contract_is_preloaded "$manifest"; then
    paths=(
      "${ADAPTER_LAUNCH_SHARED_PATHS[@]+"${ADAPTER_LAUNCH_SHARED_PATHS[@]}"}"
      "${ADAPTER_LAUNCH_SESSION_PATHS[@]+"${ADAPTER_LAUNCH_SESSION_PATHS[@]}"}"
    )
  else
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr '.normalState.sharedPaths' "$manifest")
    while IFS= read -r relative; do [ -n "$relative" ] && paths+=("$relative"); done < <(runtime_json_arr '.normalState.sessionPaths' "$manifest")
  fi

  for relative in "${paths[@]+"${paths[@]}"}"; do
    [ -n "$relative" ] || continue
    runtime_assert_safe_relative "$relative" "shared state"
    runtime_is_direct_path "$manifest" "$relative" && continue
    runtime_is_file_path "$manifest" "$relative" || continue

    runtime_relative="$relative"
    [ -z "$state_subdir" ] || runtime_relative="$state_subdir/$relative"
    runtime_path="$runtime_root/$runtime_relative"
    shared_path="$shared_root/$relative"

    # Symlinks (valid or pointing to an old shared root after an adapter change)
    # and missing entries are left for runtime_overlay_is_current / full rebuild.
    [ ! -L "$runtime_path" ] || continue
    [ -e "$runtime_path" ] || continue
    [ -f "$runtime_path" ] || continue
    if [ "$runtime_path" -ef "$shared_path" ]; then
      continue
    fi
    relative_parent="$(dirname "$runtime_relative")"
    [ "$relative_parent" = . ] || runtime_ensure_owned_directory "$runtime_root" "$relative_parent" "runtime shared state"
    if ! runtime_is_windows_shell; then
      link_count="$(runtime_file_link_count "$runtime_path")"
      [ "$link_count" -le 1 ] || abort "Refusing to reconcile shared file $relative: the runtime replacement has unexpected hardlinks."
    fi
    # Never overwrite a symlink, directory, or hardlinked backing file in shared_root.
    [ ! -L "$shared_path" ] || continue
    if [ -e "$shared_path" ]; then
      [ -f "$shared_path" ] || continue
      if ! runtime_is_windows_shell; then
        link_count="$(runtime_file_link_count "$shared_path")"
        [ "$link_count" -le 1 ] || continue
      fi
    fi

    mkdir -p "$(dirname "$shared_path")"
    mv -f "$runtime_path" "$shared_path" || abort "Cannot persist updated shared file $relative."
    runtime_link_path "$shared_path" "$runtime_path" "shared state"
  done
}

runtime_reconcile_profile_credentials() {
  local manifest="$1" profile_dir="$2" phase="$3" child_status="${4:-0}"
  runtime_with_profile_lock "$profile_dir" "reconcile profile credentials" \
    runtime_reconcile_profile_credentials_locked "$manifest" "$profile_dir" "$phase" "$child_status"
}

runtime_reconcile_overlay_post_locked() {
  local manifest="$1" profile_dir="$2" child_status="${3:-0}"
  runtime_reconcile_profile_credentials_locked "$manifest" "$profile_dir" post "$child_status"
  runtime_reconcile_shared_files_locked "$manifest" "$profile_dir"
}

runtime_reconcile_overlay_post() {
  local manifest="$1" profile_dir="$2" child_status="${3:-0}"
  runtime_with_profile_lock "$profile_dir" "reconcile profile overlay" \
    runtime_reconcile_overlay_post_locked "$manifest" "$profile_dir" "$child_status"
}

# Serialize builds across processes. A current overlay is reused so launching a
# second process never removes the runtime tree from beneath the first.
runtime_build_overlay() {
  local manifest="$1" profile_dir="$2" runtime_root shared_credential_root
  runtime_root="$profile_dir/.runtime"
  shared_credential_root="$(runtime_shared_credential_root "$manifest" "$profile_dir" 2>/dev/null || true)"
  if [ -n "$shared_credential_root" ]; then
    runtime_ensure_shared_credential_sources "$manifest" "$profile_dir" "$shared_credential_root" || return $?
  fi
  if runtime_overlay_is_current "$manifest" "$runtime_root"; then
    printf '%s\n' "$runtime_root"
    return
  fi
  runtime_with_profile_lock "$profile_dir" "build overlay" runtime_build_overlay_locked "$manifest" "$profile_dir"
}

# Build in a PID-unique staging dir and swap it into place while holding the
# profile runtime lock. Staging leftovers can therefore never belong to a live
# builder.
runtime_build_overlay_locked() {
  local manifest="$1" profile_dir="$2" shared_root shared_credential_root runtime_root staging state_subdir link_root
  shared_root="$(runtime_platform_root "$manifest")"
  [ -n "$shared_root" ] || abort "Adapter '$TOOL' has no normal-state root for $(platform)."
  mkdir -p "$shared_root"
  runtime_root="$profile_dir/.runtime"
  if runtime_overlay_is_current "$manifest" "$runtime_root"; then
    printf '%s\n' "$runtime_root"
    return
  fi
  if runtime_overlay_manifest_matches "$manifest" "$runtime_root"; then
    runtime_reconcile_profile_credentials_locked "$manifest" "$profile_dir" recover 0
    runtime_reconcile_shared_files_locked "$manifest" "$profile_dir"
    if runtime_overlay_is_current "$manifest" "$runtime_root"; then
      printf '%s\n' "$runtime_root"
      return
    fi
  fi
  shared_credential_root="$(runtime_shared_credential_root "$manifest" "$profile_dir" 2>/dev/null || true)"
  if [ -n "$shared_credential_root" ]; then
    runtime_ensure_shared_credential_sources "$manifest" "$profile_dir" "$shared_credential_root" || return $?
  fi
  if runtime_contract_is_preloaded "$manifest"; then
    state_subdir="$ADAPTER_LAUNCH_STATE_SUBDIR"
  else
    state_subdir="$(runtime_json_str '.normalState.runtimeSubdir' "$manifest")"
  fi
  [ -z "$state_subdir" ] || runtime_assert_safe_relative "$state_subdir" "runtime subdirectory"
  staging="$profile_dir/.runtime.staging.${BASHPID:-$$}"
  link_root="$staging"
  [ -n "$state_subdir" ] && link_root="$staging/$state_subdir"
  local stale
  for stale in "$profile_dir"/.runtime.staging.*; do
    [ -e "$stale" ] || continue
    [ "$stale" = "$staging" ] && continue
    find "$stale" -mindepth 1 -type l -delete 2>/dev/null || true
    rm -rf "$stale"
  done
  [ ! -L "$staging" ] || abort "Refusing to build overlay: '$staging' is a symlink."
  rm -rf "$staging"
  [ ! -e "$staging" ] || abort "Refusing to build overlay: '$staging' already exists."
  mkdir -p "$link_root"
  runtime_link_state_list "$manifest" "$shared_root" "$link_root" '.normalState.sharedPaths'
  runtime_link_state_list "$manifest" "$shared_root" "$link_root" '.normalState.sessionPaths'
  runtime_link_credentials "$manifest" "$profile_dir" "$link_root"
  [ -z "$shared_credential_root" ] || runtime_link_shared_credentials "$manifest" "$shared_credential_root" "$link_root"
  runtime_expected_manifest "$manifest" > "$staging/.runtime-manifest"
  if [ -d "$runtime_root" ] && [ ! -L "$runtime_root" ]; then
    runtime_preflight_carry_profile_state "$runtime_root" "$staging" "" "$staging/.runtime-manifest"
    runtime_carry_profile_state "$runtime_root" "$staging" "" "$staging/.runtime-manifest"
  fi
  runtime_remove_overlay "$manifest" "$runtime_root" || abort "Cannot remove previous runtime overlay '$runtime_root'."
  mv "$staging" "$runtime_root"
  printf '%s\n' "$runtime_root"
}

# Expand the six adapter placeholders against the concrete launch-time paths.
runtime_expand_value() {
  local value="$1" profile_dir="$2" profile_id="$3" auth_dir="$4" runtime_root="$5" shared_root="$6"
  value="${value//\{profileDir\}/$profile_dir}"
  value="${value//\{profileId\}/$profile_id}"
  value="${value//\{authDir\}/$auth_dir}"
  value="${value//\{runtimeRoot\}/$runtime_root}"
  value="${value//\{sharedStateRoot\}/$shared_root}"
  value="${value//\{realHome\}/$HOME}"
  printf '%s\n' "$value"
}

# Expand enforced adapter arguments and merge them after user options but before
# a literal `--`, so adapter-owned security settings win without becoming
# positional input. The result is returned in RUNTIME_LAUNCH_ARGS.
RUNTIME_LAUNCH_ARGS=()
RUNTIME_PROJECT_MCP_ARGS=()
RUNTIME_PROJECT_MCP_ENV=()

# Codex does not discover a repository's .mcp.json on its own. Translate the
# project declaration into -c overrides at launch time, keeping the shared
# ~/.codex/config.toml untouched and allowing each working directory to bring
# its own MCP servers. Secret env values and HTTP headers are passed via child
# process environment variables (`env_vars` / `env_http_headers`) whenever
# possible so they stay out of process argv. Only the nearest .mcp.json in the
# current directory's ancestor chain is considered.
runtime_prepare_project_mcp_args() {
  local tool="$1" config kind payload
  RUNTIME_PROJECT_MCP_ARGS=()
  RUNTIME_PROJECT_MCP_ENV=()
  [ "$tool" = codex ] || return 0
  if ! declare -F mcp_sync_find_project_config >/dev/null 2>&1; then
    return 0
  fi
  config="$(mcp_sync_find_project_config "$PWD" 2>/dev/null || true)"
  [ -n "$config" ] || return 0
  while IFS= read -r -d '' kind && IFS= read -r -d '' payload; do
    case "$kind" in
      ARG) RUNTIME_PROJECT_MCP_ARGS+=("$payload") ;;
      ENV) RUNTIME_PROJECT_MCP_ENV+=("$payload") ;;
    esac
  done < <(mcp_sync_run_helper emit-codex-project-overrides "$config" 2>/dev/null || true)
}

runtime_sync_claude_mcp_servers() {
  local tool="$1" profile_dir="$2" runtime_root="$3" shared_root="$4"
  if declare -F mcp_sync_for_launch >/dev/null 2>&1; then
    mcp_sync_for_launch "$tool" "$profile_dir" "$runtime_root" "$shared_root"
  fi
}

runtime_prepare_launch_args() {
  local manifest="$1" profile_dir="$2" profile_id="$3" auth_dir="$4" runtime_root="$5" shared_root="$6" adapter_arg user_arg
  shift 6
  local prepend_args=()
  local adapter_args=()
  RUNTIME_LAUNCH_ARGS=()
  if runtime_contract_is_preloaded "$manifest"; then
    for adapter_arg in "${ADAPTER_LAUNCH_PREPEND_ARGS[@]}"; do
      [ -z "$adapter_arg" ] || prepend_args+=("$(runtime_expand_value "$adapter_arg" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")")
    done
  else
    while IFS= read -r adapter_arg; do
      [ -z "$adapter_arg" ] || prepend_args+=("$(runtime_expand_value "$adapter_arg" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")")
    done < <(runtime_json_arr '.isolation.prependArgs' "$manifest")
  fi
  [ "${#prepend_args[@]}" -eq 0 ] || RUNTIME_LAUNCH_ARGS+=("${prepend_args[@]}")
  runtime_prepare_project_mcp_args "${ADAPTER_LAUNCH_TOOL:-}"
  [ "${#RUNTIME_PROJECT_MCP_ARGS[@]}" -eq 0 ] || adapter_args+=("${RUNTIME_PROJECT_MCP_ARGS[@]}")
  if runtime_contract_is_preloaded "$manifest"; then
    for adapter_arg in "${ADAPTER_LAUNCH_ARGS[@]}"; do
      [ -z "$adapter_arg" ] || adapter_args+=("$(runtime_expand_value "$adapter_arg" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")")
    done
  else
    while IFS= read -r adapter_arg; do
      [ -z "$adapter_arg" ] || adapter_args+=("$(runtime_expand_value "$adapter_arg" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")")
    done < <(runtime_json_arr '.isolation.args' "$manifest")
  fi
  local inserted=false
  for user_arg in "$@"; do
    if [ "$inserted" = false ] && [ "$user_arg" = -- ]; then
      [ "${#adapter_args[@]}" -eq 0 ] || RUNTIME_LAUNCH_ARGS+=("${adapter_args[@]}")
      inserted=true
    fi
    RUNTIME_LAUNCH_ARGS+=("$user_arg")
  done
  if [ "$inserted" = false ]; then
    [ "${#adapter_args[@]}" -eq 0 ] || RUNTIME_LAUNCH_ARGS+=("${adapter_args[@]}")
  fi
}

# Claude Code only: a profile may hold a one-year token from `claude setup-token`
# in <profile>/.oauth-token. When present it replaces the stored /login for that
# launch; otherwise the login is used. An inherited token is always dropped, so a
# profile opened from another profile's session never runs on that account. The
# token is exported instead of passed as an `env` argument, which would expose it
# in the process list. Commands that manage or renew the stored login never get it.
runtime_apply_claude_oauth_token() {
  local tool="$1" profile_dir="$2" command="${3:-}" token_file token
  [ "$tool" = claude-cli ] || return 0
  unset CLAUDE_CODE_OAUTH_TOKEN
  case "$command" in auth|doctor|login|logout|setup-token) return 0 ;; esac
  token_file="$profile_dir/.oauth-token"
  [ -e "$token_file" ] || [ -L "$token_file" ] || return 0
  if [ -f "$token_file" ] && [ ! -L "$token_file" ] && [ -r "$token_file" ]; then
    token="$(tr -d '[:space:]' < "$token_file")"
    case "$token" in
      *[!A-Za-z0-9_-]*) ;;
      sk-ant-oat*) export CLAUDE_CODE_OAUTH_TOKEN="$token"; return 0 ;;
    esac
  fi
  echo "warning: ignoring the invalid .oauth-token of '$tool/$(basename "$profile_dir")'; using its stored login." >&2
}

# Launch $binary with the adapter's isolation environment. fileOverlay builds
# a per-profile runtime view; processSecret reads the profile's secret from
# the OS credential store and injects it into the child environment only
# (fail-closed until `nini-agents auth set`); osUserCredentialStore and
# inseparable refuse to launch by design. Extra binary args follow $@.
runtime_launch_account_overlay() {
  local tool="$1" profile_dir="$2" binary="$3"; shift 3
  local manifest profile_id auth_dir runtime_root shared_root mechanism key value index
  local env_args=()
  local unset_args=()
  manifest="$(adapter_path "$tool")"
  if runtime_contract_is_preloaded "$manifest"; then
    mechanism="$ADAPTER_LAUNCH_MECHANISM"
  else
    mechanism="$(runtime_json_str '.account.mechanism' "$manifest")"
  fi
  profile_id="$(runtime_profile_id "$profile_dir")"
  [ -n "$profile_id" ] || abort "Profile '$tool/$(basename "$profile_dir")' is missing schema-v2 metadata."
  local process_secret="" secret_env_var=""
  case "$mechanism" in
    fileOverlay) ;;
    processSecret)
      secret_env_var="$(runtime_json_str '.account.secret.environmentVariable' "$manifest")"
      [ -n "$secret_env_var" ] || abort "Adapter '$tool' is missing account.secret.environmentVariable."
      local secret_target
      secret_target="$(mc_cred_target "$tool" "$profile_id" "$secret_env_var")"
      process_secret="$(mc_cred_get "$secret_target")" || \
        abort "Profile '$tool/$(basename "$profile_dir")' has no stored credential. Run: nini-agents auth set $tool/$(basename "$profile_dir")"
      ;;
    osUserCredentialStore)
      mc_osuser_ensure "$tool" "$profile_dir" "$manifest"
      mc_osuser_launch "$tool" "$profile_dir" "$binary" "$@"
      return
      ;;
    inseparable) abort "$(runtime_json_str '.account.reason' "$manifest") Create this profile with --isolated to use a separate whole-root profile." ;;
    *) abort "Unsupported schema-v2 account mechanism '$mechanism'." ;;
  esac
  auth_dir="$profile_dir/auth"
  shared_root="$(runtime_platform_root "$manifest")"
  if [ "$mechanism" = fileOverlay ]; then
    if ! runtime_root="$(runtime_build_overlay "$manifest" "$profile_dir")"; then
      abort "Cannot build the account overlay for '$tool/$(basename "$profile_dir")'. Review the specific filesystem or safety error above."
    fi
    if declare -F mcp_sync_for_launch >/dev/null 2>&1; then
      mcp_sync_for_launch "$tool" "$profile_dir" "$runtime_root" "$shared_root"
    fi
  else
    runtime_root="$shared_root"
  fi

  if runtime_contract_is_preloaded "$manifest"; then
    for ((index = 0; index < ${#ADAPTER_LAUNCH_ENV_KEYS[@]}; index++)); do
      key="${ADAPTER_LAUNCH_ENV_KEYS[$index]}"
      value="${ADAPTER_LAUNCH_ENV_VALUES[$index]}"
      [ -z "$key" ] && continue
      value="$(runtime_expand_value "$value" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")"
      env_args+=("$key=$value")
    done
    for key in "${ADAPTER_LAUNCH_CLEAR_ENV[@]}"; do
      [ -z "$key" ] || unset_args+=("-u" "$key")
    done
  else
    while IFS= read -r key; do
      [ -z "$key" ] && continue
      value="$(json_obj_val '.isolation.env' "$key" "$manifest")"
      value="$(runtime_expand_value "$value" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root")"
      env_args+=("$key=$value")
    done < <(json_obj_keys '.isolation.env' "$manifest")
    while IFS= read -r key; do
      [ -z "$key" ] || unset_args+=("-u" "$key")
    done < <(runtime_json_arr '.isolation.clearEnv' "$manifest")
  fi
  env_args+=("MULTICLI_PROFILE_ID=$profile_id")
  [ -n "$secret_env_var" ] && env_args+=("$secret_env_var=$process_secret")

  runtime_prepare_launch_args "$manifest" "$profile_dir" "$profile_id" "$auth_dir" "$runtime_root" "$shared_root" "$@"
  if [ "${#RUNTIME_PROJECT_MCP_ENV[@]}" -gt 0 ]; then
    env_args+=("${RUNTIME_PROJECT_MCP_ENV[@]}")
  fi
  runtime_apply_claude_oauth_token "$tool" "$profile_dir" "$@"
  if [ "${NINI_MACHINE_EXEC:-false}" = true ]; then
    exec env "${unset_args[@]+"${unset_args[@]}"}" "${env_args[@]+"${env_args[@]}"}" "$binary" "${RUNTIME_LAUNCH_ARGS[@]+"${RUNTIME_LAUNCH_ARGS[@]}"}"
  fi
  local child_status=0 reconcile_status=0
  env "${unset_args[@]+"${unset_args[@]}"}" "${env_args[@]+"${env_args[@]}"}" "$binary" "${RUNTIME_LAUNCH_ARGS[@]+"${RUNTIME_LAUNCH_ARGS[@]}"}" || child_status=$?
  if [ "$mechanism" = fileOverlay ]; then
    runtime_reconcile_overlay_post "$manifest" "$profile_dir" "$child_status" || reconcile_status=$?
    [ "$reconcile_status" -eq 0 ] || return "$reconcile_status"
  fi
  return "$child_status"
}
