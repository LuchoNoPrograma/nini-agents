#!/usr/bin/env bash
# Unified MCP configuration synchronization for nini-agents.
#
# Projects a single shared global MCP source ($MULTICLI_HOME/.shared/mcp.json,
# falling back read-only to ~/.claude.json when absent) plus an optional nearest
# project .mcp.json into Claude Code, Codex CLI, Antigravity CLI (agy), and
# Gemini CLI without leaking secrets or dirtying repository working trees.

mcp_sync_shared_source_path() {
  if [ -n "${MULTICLI_MCP_SOURCE:-}" ]; then
    printf '%s\n' "$MULTICLI_MCP_SOURCE"
  else
    printf '%s/.shared/mcp.json\n' "$BASE"
  fi
}

mcp_sync_python_bin() {
  if command -v python3 >/dev/null 2>&1; then
    printf 'python3\n'
    return 0
  fi
  if command -v python >/dev/null 2>&1; then
    if python -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' >/dev/null 2>&1; then
      printf 'python\n'
      return 0
    fi
  fi
  return 1
}

mcp_sync_find_project_config() {
  local directory="${1:-$PWD}" config
  while :; do
    config="$directory/.mcp.json"
    if [ -f "$config" ]; then
      printf '%s\n' "$config"
      return 0
    fi
    [ "$directory" = / ] && return 1
    local parent
    parent="$(dirname "$directory")"
    [ "$parent" != "$directory" ] || return 1
    directory="$parent"
  done
}

# Run the unified Python 3 MCP projection engine. Never prints secret values
# (env, headers, URLs) to stdout or stderr; callers control output strictly.
mcp_sync_run_helper() {
  local py
  py="$(mcp_sync_python_bin)" || {
    warn "python3 is required for unified MCP synchronization."
    return 1
  }
  "$py" - "$@" <<'PY'
import json
import os
import re
import sys
import tempfile

try:
    import tomllib
except ImportError:
    tomllib = None


def atomic_write_text(path: str, content: str, mode: int = 0o600) -> bool:
    parent = os.path.dirname(os.path.abspath(path))
    os.makedirs(parent, exist_ok=True)
    if os.path.exists(path) and not os.path.islink(path):
        try:
            with open(path, "r", encoding="utf-8") as fh:
                if fh.read() == content:
                    return False
        except OSError:
            pass
    fd, tmp_path = tempfile.mkstemp(
        prefix=".mcp-sync.", dir=parent, text=True
    )
    try:
        try:
            os.chmod(tmp_path, mode)
        except OSError:
            pass
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.replace(tmp_path, path)
        return True
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def read_json_object(path: str, allow_empty: bool = False):
    if not path or not os.path.isfile(path) or os.path.islink(path):
        return None, "missing"
    try:
        with open(path, "r", encoding="utf-8") as fh:
            raw = fh.read()
    except OSError:
        return None, "unreadable"
    if not raw.strip():
        return ({}, "empty") if allow_empty else (None, "empty")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        return None, "invalid"
    if not isinstance(data, dict):
        return None, "invalid"
    return data, "ok"


def read_managed_names(sidecar_path: str) -> set:
    data, status = read_json_object(sidecar_path, allow_empty=True)
    if status != "ok" or not isinstance(data, dict):
        return set()
    names = data.get("managedServers")
    if not isinstance(names, list):
        return set()
    return {str(x) for x in names if isinstance(x, str) and x}


def write_managed_names(sidecar_path: str, names) -> None:
    payload = json.dumps(
        {"schemaVersion": 1, "managedServers": sorted(set(names))},
        indent=2,
        ensure_ascii=False,
    ) + "\n"
    atomic_write_text(sidecar_path, payload, mode=0o600)


def normalize_server(raw):
    """Normalize a single MCP server declaration into canonical form.

    Returns dict with keys:
      transport: 'stdio' | 'http' | 'sse'
      disabled: bool
      command, args, env, cwd  (for stdio)
      url, headers             (for http/sse)
      raw_claude_compatible    (original dict for preserving exact keys)
    """
    if not isinstance(raw, dict):
        return None
    disabled = bool(raw.get("disabled") is True or raw.get("enabled") is False)
    raw_type = str(raw.get("type", "") or "").strip().lower()
    url_val = None
    for key in ("url", "httpUrl", "serverUrl"):
        val = raw.get(key)
        if isinstance(val, str) and val.strip():
            url_val = val.strip()
            break
    cmd_val = raw.get("command")
    if isinstance(cmd_val, str):
        cmd_val = cmd_val.strip()
    else:
        cmd_val = ""

    if raw_type == "sse":
        transport = "sse"
    elif raw_type in ("http", "streamable-http", "streamablehttp"):
        transport = "http"
    elif raw_type == "stdio":
        transport = "stdio"
    elif cmd_val:
        transport = "stdio"
    elif url_val:
        transport = "http"
    else:
        return None

    headers = {}
    for hkey in ("headers", "http_headers"):
        raw_h = raw.get(hkey)
        if isinstance(raw_h, dict):
            for k, v in raw_h.items():
                if isinstance(k, str) and k and v is not None:
                    headers[k] = str(v)

    if transport == "stdio":
        if not cmd_val:
            return None
        args = []
        if isinstance(raw.get("args"), list):
            args = [str(a) for a in raw["args"]]
        env = {}
        if isinstance(raw.get("env"), dict):
            for k, v in raw["env"].items():
                if isinstance(k, str) and k and v is not None:
                    env[k] = str(v)
        cwd = raw.get("cwd")
        cwd = cwd.strip() if isinstance(cwd, str) and cwd.strip() else None
        return {
            "transport": "stdio",
            "disabled": disabled,
            "command": cmd_val,
            "args": args,
            "env": env,
            "cwd": cwd,
            "raw": raw,
        }
    else:
        if not url_val:
            return None
        return {
            "transport": transport,
            "disabled": disabled,
            "url": url_val,
            "headers": headers,
            "raw": raw,
        }


def load_canonical_source(shared_path: str, native_claude_path: str):
    """Load global MCP servers from shared_path, or fallback to native_claude_path."""
    if shared_path and os.path.isfile(shared_path) and not os.path.islink(shared_path):
        data, status = read_json_object(shared_path, allow_empty=False)
        if status != "ok":
            return None, shared_path, status
        servers = data.get("mcpServers")
        if servers is None:
            return {}, shared_path, "ok"
        if not isinstance(servers, dict):
            return None, shared_path, "invalid"
        return servers, shared_path, "ok"

    if native_claude_path and os.path.isfile(native_claude_path) and not os.path.islink(native_claude_path):
        data, status = read_json_object(native_claude_path, allow_empty=False)
        if status != "ok":
            return None, native_claude_path, status
        servers = data.get("mcpServers")
        if servers is None:
            return {}, native_claude_path, "ok"
        if not isinstance(servers, dict):
            return None, native_claude_path, "invalid"
        return servers, native_claude_path, "ok"

    return {}, "", "missing"


def load_project_servers(project_path: str):
    if not project_path or not os.path.isfile(project_path):
        return {}, "missing"
    data, status = read_json_object(project_path, allow_empty=False)
    if status != "ok":
        return None, status
    servers = data.get("mcpServers")
    if not isinstance(servers, dict):
        return {}, "ok"
    return servers, "ok"


def to_claude_entry(norm: dict):
    if norm["disabled"]:
        return None
    raw = norm["raw"]
    if norm["transport"] == "stdio":
        # Preserve original minimal shape when already Claude-native.
        if "command" in raw and "httpUrl" not in raw and "serverUrl" not in raw:
            out = {}
            for k in ("type", "command", "args", "env", "cwd"):
                if k in raw:
                    out[k] = raw[k]
            return out
        out = {"type": "stdio", "command": norm["command"]}
        if norm["args"]:
            out["args"] = norm["args"]
        if norm["env"]:
            out["env"] = norm["env"]
        if norm["cwd"]:
            out["cwd"] = norm["cwd"]
        return out
    else:
        out = {"type": norm["transport"], "url": norm["url"]}
        if norm["headers"]:
            out["headers"] = norm["headers"]
        return out


def to_agy_entry(name: str, norm: dict, warnings: list):
    if norm["transport"] == "sse":
        warnings.append(
            f"Skipping legacy SSE MCP server '{name}' for agy-cli (Streamable HTTP only)."
        )
        return None
    if norm["transport"] == "stdio":
        out = {"command": norm["command"], "disabled": norm["disabled"]}
        if norm["args"]:
            out["args"] = norm["args"]
        if norm["env"]:
            out["env"] = norm["env"]
        if norm["cwd"]:
            out["cwd"] = norm["cwd"]
        return out
    else:
        out = {"url": norm["url"], "disabled": norm["disabled"]}
        if norm["headers"]:
            out["headers"] = norm["headers"]
        return out


def to_gemini_entry(norm: dict):
    if norm["disabled"]:
        return None
    if norm["transport"] == "stdio":
        out = {"command": norm["command"]}
        if norm["args"]:
            out["args"] = norm["args"]
        if norm["env"]:
            out["env"] = norm["env"]
        if norm["cwd"]:
            out["cwd"] = norm["cwd"]
        return out
    elif norm["transport"] == "http":
        out = {"httpUrl": norm["url"]}
        if norm["headers"]:
            out["headers"] = norm["headers"]
        return out
    else:
        out = {"url": norm["url"]}
        if norm["headers"]:
            out["headers"] = norm["headers"]
        return out


def toml_escape_string(val: str) -> str:
    return json.dumps(val, ensure_ascii=False)


def toml_format_key(key: str) -> str:
    if re.fullmatch(r"[A-Za-z0-9_-]+", key):
        return key
    return toml_escape_string(key)


def parse_toml_header_server(line: str):
    """If line is a TOML table header under mcp_servers.<name>[...], return <name>."""
    stripped = line.strip()
    if not stripped.startswith("[") or stripped.startswith("[["):
        return None
    # Strip trailing comment outside quotes
    in_quote = None
    escaped = False
    end_bracket = -1
    for i, ch in enumerate(stripped):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and in_quote == '"':
            escaped = True
            continue
        if in_quote:
            if ch == in_quote:
                in_quote = None
            continue
        if ch in ('"', "'"):
            in_quote = ch
        elif ch == "]":
            end_bracket = i
            break
    if end_bracket <= 0:
        return None
    inner = stripped[1:end_bracket].strip()
    # Split dotted key segments respecting quotes
    parts = []
    buf = []
    in_quote = None
    escaped = False
    for ch in inner:
        if escaped:
            buf.append(ch)
            escaped = False
            continue
        if ch == "\\" and in_quote == '"':
            buf.append(ch)
            escaped = True
            continue
        if in_quote:
            buf.append(ch)
            if ch == in_quote:
                in_quote = None
            continue
        if ch in ('"', "'"):
            in_quote = ch
            buf.append(ch)
        elif ch == ".":
            parts.append("".join(buf).strip())
            buf = []
        else:
            buf.append(ch)
    parts.append("".join(buf).strip())
    if len(parts) < 2:
        return None
    first = parts[0]
    if first.startswith('"') and first.endswith('"'):
        try:
            first = json.loads(first)
        except json.JSONDecodeError:
            return None
    elif first.startswith("'") and first.endswith("'"):
        first = first[1:-1]
    if first != "mcp_servers":
        return None
    second = parts[1]
    if second.startswith('"') and second.endswith('"'):
        try:
            second = json.loads(second)
        except json.JSONDecodeError:
            return None
    elif second.startswith("'") and second.endswith("'"):
        second = second[1:-1]
    return second


def render_codex_toml_server(name: str, norm: dict) -> str:
    skey = toml_format_key(name)
    lines = [f"[mcp_servers.{skey}]"]
    if norm["disabled"]:
        lines.append("enabled = false")
    if norm["transport"] == "stdio":
        lines.append(f"command = {toml_escape_string(norm['command'])}")
        if norm["args"]:
            args_rendered = ", ".join(toml_escape_string(a) for a in norm["args"])
            lines.append(f"args = [{args_rendered}]")
        if norm["cwd"]:
            lines.append(f"cwd = {toml_escape_string(norm['cwd'])}")
        if norm["env"]:
            lines.append("")
            lines.append(f"[mcp_servers.{skey}.env]")
            for k in sorted(norm["env"].keys()):
                lines.append(f"{toml_format_key(k)} = {toml_escape_string(norm['env'][k])}")
    else:
        lines.append(f"url = {toml_escape_string(norm['url'])}")
        if norm["headers"]:
            lines.append("")
            lines.append(f"[mcp_servers.{skey}.http_headers]")
            for k in sorted(norm["headers"].keys()):
                lines.append(f"{toml_format_key(k)} = {toml_escape_string(norm['headers'][k])}")
    return "\n".join(lines) + "\n"


def action_project_claude(args):
    shared_path, native_claude_path, target_path, sidecar_path, create_if_missing = args
    create_flag = create_if_missing == "1"

    if not os.path.isfile(target_path) or os.path.islink(target_path):
        if not create_flag:
            return 0
        target_data = {}
    else:
        target_data, status = read_json_object(target_path, allow_empty=True)
        if status == "empty":
            target_data = {}
        elif status != "ok":
            sys.stderr.write(
                f"Warning: Cannot share MCP servers into '{target_path}'; launching with the profile's own MCP configuration.\n"
            )
            return 0

    global_servers, used_source, src_status = load_canonical_source(shared_path, native_claude_path)
    if src_status not in ("ok", "missing"):
        sys.stderr.write(
            f"Warning: Cannot share MCP servers from '{used_source}'; launching with the profile's own MCP configuration.\n"
        )
        return 0

    prev_managed = read_managed_names(sidecar_path) if sidecar_path else set()
    existing_mcp = target_data.get("mcpServers")
    merged_mcp = dict(existing_mcp) if isinstance(existing_mcp, dict) else {}

    new_managed = set()
    projected = {}
    for name, raw in (global_servers or {}).items():
        norm = normalize_server(raw)
        if norm is None:
            continue
        entry = to_claude_entry(norm)
        new_managed.add(name)
        if entry is not None:
            projected[name] = entry

    for stale in prev_managed - set(projected.keys()):
        merged_mcp.pop(stale, None)
    merged_mcp.update(projected)

    if merged_mcp or "mcpServers" in target_data:
        target_data["mcpServers"] = merged_mcp

    # Preserve existing Claude behavior: copy project-local mcpServers from native
    # ~/.claude.json only for projects already opened by the target profile.
    if (
        native_claude_path
        and os.path.abspath(native_claude_path) != os.path.abspath(target_path)
        and os.path.isfile(native_claude_path)
        and not os.path.islink(native_claude_path)
    ):
        native_data, native_status = read_json_object(native_claude_path, allow_empty=False)
        if native_status == "ok":
            native_projects = native_data.get("projects")
            target_projects = target_data.get("projects")
            if isinstance(native_projects, dict) and isinstance(target_projects, dict):
                for proj_key, proj_val in native_projects.items():
                    if not isinstance(proj_val, dict):
                        continue
                    proj_mcp = proj_val.get("mcpServers")
                    if not isinstance(proj_mcp, dict) or not proj_mcp:
                        continue
                    if isinstance(target_projects.get(proj_key), dict):
                        cur = target_projects[proj_key].get("mcpServers")
                        updated = dict(cur) if isinstance(cur, dict) else {}
                        updated.update(proj_mcp)
                        target_projects[proj_key]["mcpServers"] = updated
        elif native_status != "missing":
            sys.stderr.write(
                f"Warning: Cannot share MCP servers from '{native_claude_path}'; launching with the profile's own MCP configuration.\n"
            )

    content = json.dumps(target_data, indent=2, ensure_ascii=False) + "\n"
    atomic_write_text(target_path, content, mode=0o600)
    if sidecar_path:
        write_managed_names(sidecar_path, new_managed)
    return 0


def action_project_codex_toml(args):
    shared_path, native_claude_path, target_path, sidecar_path = args
    if tomllib is None:
        sys.stderr.write("Warning: Python tomllib unavailable; skipping Codex config.toml MCP sync.\n")
        return 0

    global_servers, used_source, src_status = load_canonical_source(shared_path, native_claude_path)
    if src_status not in ("ok", "missing"):
        sys.stderr.write(f"Warning: Cannot read shared MCP source '{used_source}' for Codex sync.\n")
        return 0
    if src_status == "missing" and not (sidecar_path and os.path.isfile(sidecar_path)):
        return 0

    existing_text = ""
    if os.path.isfile(target_path) and not os.path.islink(target_path):
        try:
            with open(target_path, "r", encoding="utf-8") as fh:
                existing_text = fh.read()
        except OSError:
            sys.stderr.write(f"Warning: Cannot read '{target_path}' for Codex MCP sync.\n")
            return 0
        if existing_text.strip():
            try:
                tomllib.loads(existing_text)
            except Exception:
                sys.stderr.write(f"Warning: Existing '{target_path}' is not valid TOML; skipping Codex MCP sync.\n")
                return 0

    prev_managed = read_managed_names(sidecar_path) if sidecar_path else set()
    normalized = {}
    for name, raw in (global_servers or {}).items():
        norm = normalize_server(raw)
        if norm is not None:
            normalized[name] = norm

    new_managed = set(normalized.keys())
    remove_names = prev_managed | new_managed

    # Strip only previously/newly managed [mcp_servers.<name>] tables and subtables,
    # keeping all comments, top-level keys, [projects.*], and manual [mcp_servers.*].
    kept_lines = []
    skipping = False
    for line in existing_text.splitlines(keepends=True):
        stripped = line.strip()
        if stripped.startswith("[") and not stripped.startswith("[["):
            srv = parse_toml_header_server(line)
            skipping = srv is not None and srv in remove_names
        elif stripped.startswith("[["):
            skipping = False
        if not skipping:
            kept_lines.append(line)

    base_text = "".join(kept_lines).rstrip()
    blocks = []
    if base_text:
        blocks.append(base_text + "\n")
    for name in sorted(normalized.keys()):
        blocks.append(render_codex_toml_server(name, normalized[name]))

    final_text = "\n".join(b.rstrip("\n") for b in blocks if b.strip())
    if final_text:
        final_text += "\n"

    # Strict TOML validation before touching the file on disk.
    try:
        tomllib.loads(final_text)
    except Exception:
        sys.stderr.write("Warning: Generated Codex TOML failed validation; keeping existing config.toml unchanged.\n")
        return 1

    atomic_write_text(target_path, final_text, mode=0o600)
    if sidecar_path:
        write_managed_names(sidecar_path, new_managed)
    return 0


def action_emit_codex_project_overrides(args):
    project_path = args[0]
    project_servers, status = load_project_servers(project_path)
    if status != "ok" or not project_servers:
        return 0

    normalized = {}
    for name in sorted(project_servers.keys()):
        norm = normalize_server(project_servers[name])
        if norm is not None:
            normalized[name] = norm

    # Detect env variable names that collide with different values across servers.
    env_values = {}
    colliding_env_keys = set()
    for norm in normalized.values():
        if norm["transport"] != "stdio":
            continue
        for k, v in norm["env"].items():
            if k in env_values and env_values[k] != v:
                colliding_env_keys.add(k)
            else:
                env_values[k] = v

    out_records = []
    hdr_index = 0
    exported_env = {}

    for name in sorted(normalized.keys()):
        norm = normalized[name]
        skey = toml_format_key(name)
        if norm["disabled"]:
            out_records.append(("ARG", "-c"))
            out_records.append(("ARG", f"mcp_servers.{skey}.enabled=false"))
        if norm["transport"] == "stdio":
            out_records.append(("ARG", "-c"))
            out_records.append(("ARG", f"mcp_servers.{skey}.command={toml_escape_string(norm['command'])}"))
            args_rendered = ", ".join(toml_escape_string(a) for a in norm["args"])
            out_records.append(("ARG", "-c"))
            out_records.append(("ARG", f"mcp_servers.{skey}.args=[{args_rendered}]"))
            if norm["cwd"]:
                out_records.append(("ARG", "-c"))
                out_records.append(("ARG", f"mcp_servers.{skey}.cwd={toml_escape_string(norm['cwd'])}"))

            safe_vars = []
            inline_env = {}
            for k in sorted(norm["env"].keys()):
                if k in colliding_env_keys:
                    inline_env[k] = norm["env"][k]
                else:
                    safe_vars.append(k)
                    exported_env[k] = norm["env"][k]
            if safe_vars:
                vars_rendered = ", ".join(toml_escape_string(k) for k in safe_vars)
                out_records.append(("ARG", "-c"))
                out_records.append(("ARG", f"mcp_servers.{skey}.env_vars=[{vars_rendered}]"))
            if inline_env:
                pairs = ", ".join(
                    f"{toml_escape_string(k)} = {toml_escape_string(v)}"
                    for k, v in sorted(inline_env.items())
                )
                out_records.append(("ARG", "-c"))
                out_records.append(("ARG", f"mcp_servers.{skey}.env={{{pairs}}}"))
        else:
            out_records.append(("ARG", "-c"))
            out_records.append(("ARG", f"mcp_servers.{skey}.url={toml_escape_string(norm['url'])}"))
            if norm["headers"]:
                hdr_pairs = []
                for hk in sorted(norm["headers"].keys()):
                    hdr_index += 1
                    env_name = f"NINI_MCP_HDR_{hdr_index}"
                    exported_env[env_name] = norm["headers"][hk]
                    hdr_pairs.append(f"{toml_escape_string(hk)} = {toml_escape_string(env_name)}")
                out_records.append(("ARG", "-c"))
                out_records.append(("ARG", f"mcp_servers.{skey}.env_http_headers={{{', '.join(hdr_pairs)}}}"))

    buf = sys.stdout.buffer
    for kind, val in out_records:
        buf.write(kind.encode("utf-8") + b"\0" + val.encode("utf-8") + b"\0")
    for k in sorted(exported_env.keys()):
        buf.write(b"ENV\0" + f"{k}={exported_env[k]}".encode("utf-8") + b"\0")
    buf.flush()
    return 0


def action_project_agy(args):
    shared_path, native_claude_path, project_path, target_path, sidecar_path = args

    global_servers, used_source, src_status = load_canonical_source(shared_path, native_claude_path)
    if src_status not in ("ok", "missing"):
        sys.stderr.write(f"Warning: Cannot read shared MCP source '{used_source}' for agy-cli.\n")
        global_servers = {}

    project_servers = {}
    if project_path:
        ps, pstatus = load_project_servers(project_path)
        if pstatus == "ok" and ps:
            project_servers = ps
        elif pstatus not in ("ok", "missing"):
            sys.stderr.write(f"Warning: Ignoring unreadable project MCP file '{project_path}'.\n")

    combined = dict(global_servers or {})
    combined.update(project_servers)

    target_data, tstatus = read_json_object(target_path, allow_empty=True)
    if tstatus in ("missing", "empty"):
        target_data = {}
    elif tstatus != "ok":
        sys.stderr.write(f"Warning: Existing '{target_path}' is invalid JSON; skipping agy-cli MCP sync.\n")
        return 0

    prev_managed = read_managed_names(sidecar_path) if sidecar_path else set()
    if not combined and not prev_managed:
        return 0

    existing_mcp = target_data.get("mcpServers")
    merged_mcp = dict(existing_mcp) if isinstance(existing_mcp, dict) else {}

    warnings = []
    projected = {}
    for name in sorted(combined.keys()):
        norm = normalize_server(combined[name])
        if norm is None:
            continue
        entry = to_agy_entry(name, norm, warnings)
        if entry is not None:
            projected[name] = entry

    for stale in prev_managed - set(projected.keys()):
        merged_mcp.pop(stale, None)
    merged_mcp.update(projected)

    target_data["mcpServers"] = merged_mcp
    content = json.dumps(target_data, indent=2, ensure_ascii=False) + "\n"
    atomic_write_text(target_path, content, mode=0o600)
    if sidecar_path:
        write_managed_names(sidecar_path, projected.keys())
    for w in warnings:
        sys.stderr.write(f"Warning: {w}\n")
    return 0


def action_project_gemini(args):
    shared_path, native_claude_path, project_path, base_settings_path, target_path, sidecar_path = args

    global_servers, used_source, src_status = load_canonical_source(shared_path, native_claude_path)
    if src_status not in ("ok", "missing"):
        sys.stderr.write(f"Warning: Cannot read shared MCP source '{used_source}' for gemini-cli.\n")
        global_servers = {}

    project_servers = {}
    if project_path:
        ps, pstatus = load_project_servers(project_path)
        if pstatus == "ok" and ps:
            project_servers = ps
        elif pstatus not in ("ok", "missing"):
            sys.stderr.write(f"Warning: Ignoring unreadable project MCP file '{project_path}'.\n")

    combined = dict(global_servers or {})
    combined.update(project_servers)

    # Start from target_path if present and not symlink; otherwise seed from base_settings_path
    # so all user settings (security, theme, etc.) are preserved intact.
    target_data = {}
    if os.path.isfile(target_path) and not os.path.islink(target_path):
        data, tstatus = read_json_object(target_path, allow_empty=True)
        if tstatus == "ok":
            target_data = data
        elif tstatus not in ("missing", "empty"):
            sys.stderr.write(f"Warning: Existing '{target_path}' is invalid JSON; skipping gemini-cli MCP sync.\n")
            return 0
    if base_settings_path and os.path.abspath(base_settings_path) != os.path.abspath(target_path):
        base_data, bstatus = read_json_object(base_settings_path, allow_empty=True)
        if bstatus == "ok" and isinstance(base_data, dict):
            # Keep user settings from global settings.json synchronized while keeping target mcpServers.
            preserved_mcp = target_data.get("mcpServers")
            merged_base = dict(base_data)
            if preserved_mcp is not None:
                merged_base["mcpServers"] = preserved_mcp
            target_data = merged_base

    prev_managed = read_managed_names(sidecar_path) if sidecar_path else set()
    if not combined and not prev_managed:
        return 0

    existing_mcp = target_data.get("mcpServers")
    merged_mcp = dict(existing_mcp) if isinstance(existing_mcp, dict) else {}

    projected = {}
    for name in sorted(combined.keys()):
        norm = normalize_server(combined[name])
        if norm is None:
            continue
        entry = to_gemini_entry(norm)
        if entry is not None:
            projected[name] = entry

    for stale in prev_managed - set(projected.keys()):
        merged_mcp.pop(stale, None)
    merged_mcp.update(projected)

    target_data["mcpServers"] = merged_mcp
    content = json.dumps(target_data, indent=2, ensure_ascii=False) + "\n"
    atomic_write_text(target_path, content, mode=0o600)
    if sidecar_path:
        write_managed_names(sidecar_path, projected.keys())
    return 0


def action_bootstrap(args):
    shared_path, native_claude_path, codex_toml_path, profiles_base, include_profiles = args
    include_prof = include_profiles == "1"
    collected = {}

    # 1. Existing Codex global config.toml
    if tomllib is not None and codex_toml_path and os.path.isfile(codex_toml_path):
        try:
            with open(codex_toml_path, "r", encoding="utf-8") as fh:
                cdata = tomllib.loads(fh.read())
            cmcp = cdata.get("mcp_servers")
            if isinstance(cmcp, dict):
                for name, raw in cmcp.items():
                    norm = normalize_server(raw)
                    if norm is None:
                        continue
                    entry = to_claude_entry(norm)
                    if entry is not None:
                        collected[name] = entry
        except Exception:
            pass

    # 2. Existing Claude profiles (optional)
    if include_prof and profiles_base and os.path.isdir(profiles_base):
        claude_dir = os.path.join(profiles_base, "claude-cli")
        if os.path.isdir(claude_dir):
            for entry_name in sorted(os.listdir(claude_dir)):
                pjson = os.path.join(claude_dir, entry_name, ".runtime", ".claude.json")
                pdata, pstatus = read_json_object(pjson, allow_empty=False)
                if pstatus == "ok":
                    pmcp = pdata.get("mcpServers")
                    if isinstance(pmcp, dict):
                        for name, raw in pmcp.items():
                            norm = normalize_server(raw)
                            if norm is None:
                                continue
                            entry = to_claude_entry(norm)
                            if entry is not None:
                                collected[name] = entry

    # 3. Native ~/.claude.json
    ndata, nstatus = read_json_object(native_claude_path, allow_empty=False)
    if nstatus == "ok":
        nmcp = ndata.get("mcpServers")
        if isinstance(nmcp, dict):
            for name, raw in nmcp.items():
                norm = normalize_server(raw)
                if norm is None:
                    continue
                entry = to_claude_entry(norm)
                if entry is not None:
                    collected[name] = entry

    # 4. Existing shared_path wins so bootstrap never overwrites user-managed entries.
    sdata, sstatus = read_json_object(shared_path, allow_empty=True)
    if sstatus == "ok":
        smcp = sdata.get("mcpServers")
        if isinstance(smcp, dict):
            for name, raw in smcp.items():
                if isinstance(raw, dict):
                    collected[name] = raw

    payload = json.dumps({"mcpServers": dict(sorted(collected.items()))}, indent=2, ensure_ascii=False) + "\n"
    atomic_write_text(shared_path, payload, mode=0o600)
    # Print ONLY sanitized names, never values/URLs/env.
    print(json.dumps({"source": shared_path, "servers": sorted(collected.keys())}, ensure_ascii=False))
    return 0


def main():
    if len(sys.argv) < 2:
        sys.exit(2)
    action = sys.argv[1]
    rest = sys.argv[2:]
    if action == "project-claude":
        sys.exit(action_project_claude(rest))
    elif action == "project-codex-toml":
        sys.exit(action_project_codex_toml(rest))
    elif action == "emit-codex-project-overrides":
        sys.exit(action_emit_codex_project_overrides(rest))
    elif action == "project-agy":
        sys.exit(action_project_agy(rest))
    elif action == "project-gemini":
        sys.exit(action_project_gemini(rest))
    elif action == "bootstrap":
        sys.exit(action_bootstrap(rest))
    else:
        sys.stderr.write(f"Unknown mcp-sync action: {action}\n")
        sys.exit(2)


if __name__ == "__main__":
    main()
PY
}

mcp_sync_profile_claude_locked() {
  local shared_source="$1" native_claude="$2" target="$3" sidecar="$4" create_flag="${5:-0}"
  mcp_sync_run_helper project-claude "$shared_source" "$native_claude" "$target" "$sidecar" "$create_flag"
}

mcp_sync_profile_agy_locked() {
  local shared_source="$1" native_claude="$2" project_config="$3" target="$4" sidecar="$5"
  mcp_sync_run_helper project-agy "$shared_source" "$native_claude" "$project_config" "$target" "$sidecar"
}

mcp_sync_profile_gemini_locked() {
  local shared_source="$1" native_claude="$2" project_config="$3" base_settings="$4" target="$5" sidecar="$6"
  mcp_sync_run_helper project-gemini "$shared_source" "$native_claude" "$project_config" "$base_settings" "$target" "$sidecar"
}

# Synchronize MCP servers for an interactive profile launch.
# Machine exec calls (e.g., usage probes, app-server, login) skip this so they
# stay fast and never emit warnings on JSON-RPC/stdout transports.
mcp_sync_for_launch() {
  local tool="$1" profile_dir="$2" runtime_root="$3" shared_root="$4"
  [ "${NINI_MACHINE_EXEC:-false}" = true ] && return 0

  local shared_source native_claude project_config=""
  shared_source="$(mcp_sync_shared_source_path)"
  native_claude="$HOME/.claude.json"
  project_config="$(mcp_sync_find_project_config "$PWD" 2>/dev/null || true)"

  case "$tool" in
    claude-cli)
      local native_for_claude target sidecar
      native_for_claude="$(dirname "$shared_root")/.claude.json"
      target="$runtime_root/.claude.json"
      sidecar="$runtime_root/.mcp-sync-managed.json"
      [ -f "$target" ] && [ ! -L "$target" ] || return 0
      if [ ! -f "$shared_source" ] && [ ! -f "$native_for_claude" ]; then
        return 0
      fi
      runtime_with_profile_lock "$profile_dir" "share MCP servers" \
        mcp_sync_profile_claude_locked "$shared_source" "$native_for_claude" "$target" "$sidecar" "0"
      ;;
    codex)
      local codex_toml="$shared_root/config.toml"
      local codex_sidecar="$BASE/.shared/.mcp-sync-codex-global.json"
      if [ -f "$shared_source" ] || [ -f "$codex_sidecar" ]; then
        mcp_sync_run_helper project-codex-toml "$shared_source" "$native_claude" "$codex_toml" "$codex_sidecar" || true
      fi
      ;;
    agy-cli)
      local agy_target="$runtime_root/.gemini/config/mcp_config.json"
      local agy_sidecar="$runtime_root/.gemini/config/.mcp-sync-managed.json"
      if [ -f "$shared_source" ] || [ -f "$native_claude" ] || [ -n "$project_config" ] || [ -f "$agy_sidecar" ]; then
        runtime_with_profile_lock "$profile_dir" "sync agy MCP servers" \
          mcp_sync_profile_agy_locked "$shared_source" "$native_claude" "$project_config" "$agy_target" "$agy_sidecar" || true
      fi
      ;;
    gemini-cli)
      local gemini_global="$shared_root/settings.json"
      local gemini_global_sidecar="$BASE/.shared/.mcp-sync-gemini-global.json"
      if [ -f "$shared_source" ] || [ -f "$native_claude" ] || [ -f "$gemini_global_sidecar" ]; then
        mcp_sync_run_helper project-gemini "$shared_source" "$native_claude" "" "$gemini_global" "$gemini_global" "$gemini_global_sidecar" || true
      fi
      local gemini_target="$runtime_root/.gemini/settings.json"
      local gemini_sidecar="$runtime_root/.gemini/.mcp-sync-managed.json"
      if [ -f "$shared_source" ] || [ -f "$native_claude" ] || [ -n "$project_config" ] || [ -f "$gemini_sidecar" ]; then
        runtime_with_profile_lock "$profile_dir" "sync gemini MCP servers" \
          mcp_sync_profile_gemini_locked "$shared_source" "$native_claude" "$project_config" "$gemini_global" "$gemini_target" "$gemini_sidecar" || true
      fi
      ;;
  esac
}

# Global + existing-profiles MCP synchronization (`nini-agents mcp sync`).
# Never writes project-level .mcp.json servers into global configs.
mcp_sync_all() {
  local source_override="" global_only=false
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --global-only) global_only=true; shift ;;
      --source)
        [ "$#" -ge 2 ] || abort "Usage: nini-agents mcp sync [--global-only] [--source <path>]"
        source_override="$2"; shift 2 ;;
      *) abort "Unknown option for mcp sync: $1" ;;
    esac
  done

  local shared_source native_claude
  if [ -n "$source_override" ]; then
    shared_source="$source_override"
  else
    shared_source="$(mcp_sync_shared_source_path)"
  fi
  native_claude="$HOME/.claude.json"

  # 1. Global Codex (~/.codex/config.toml)
  if [ -d "$HOME/.codex" ] || [ -f "$shared_source" ] || [ -f "$native_claude" ]; then
    mcp_sync_run_helper project-codex-toml \
      "$shared_source" "$native_claude" \
      "$HOME/.codex/config.toml" \
      "$BASE/.shared/.mcp-sync-codex-global.json"
  fi

  # 2. Global Claude (~/.claude.json) if it exists or shared source exists
  if [ -f "$native_claude" ]; then
    mcp_sync_run_helper project-claude \
      "$shared_source" "$native_claude" \
      "$native_claude" \
      "$BASE/.shared/.mcp-sync-claude-global.json" "0"
  fi

  # 3. Global Antigravity (~/.gemini/config/mcp_config.json)
  if [ -d "$HOME/.gemini" ] || [ -f "$shared_source" ] || [ -f "$native_claude" ]; then
    mcp_sync_run_helper project-agy \
      "$shared_source" "$native_claude" "" \
      "$HOME/.gemini/config/mcp_config.json" \
      "$BASE/.shared/.mcp-sync-agy-global.json"
  fi

  # 4. Global Gemini CLI (~/.gemini/settings.json)
  if [ -d "$HOME/.gemini" ] || [ -f "$shared_source" ] || [ -f "$native_claude" ]; then
    mcp_sync_run_helper project-gemini \
      "$shared_source" "$native_claude" "" \
      "$HOME/.gemini/settings.json" \
      "$HOME/.gemini/settings.json" \
      "$BASE/.shared/.mcp-sync-gemini-global.json"
  fi

  if [ "$global_only" = false ] && [ -d "$BASE" ]; then
    local pdir target sidecar
    # Existing Claude profiles (only those that already have .runtime/.claude.json)
    for pdir in "$BASE/claude-cli"/*; do
      [ -d "$pdir" ] || continue
      target="$pdir/.runtime/.claude.json"
      [ -f "$target" ] && [ ! -L "$target" ] || continue
      sidecar="$pdir/.runtime/.mcp-sync-managed.json"
      runtime_with_profile_lock "$pdir" "share MCP servers" \
        mcp_sync_profile_claude_locked "$shared_source" "$native_claude" "$target" "$sidecar" "0"
    done
    # Existing Antigravity profiles (only those with an initialized .runtime)
    for pdir in "$BASE/agy-cli"/*; do
      [ -d "$pdir/.runtime" ] || continue
      target="$pdir/.runtime/.gemini/config/mcp_config.json"
      sidecar="$pdir/.runtime/.gemini/config/.mcp-sync-managed.json"
      runtime_with_profile_lock "$pdir" "sync agy MCP servers" \
        mcp_sync_profile_agy_locked "$shared_source" "$native_claude" "" "$target" "$sidecar"
    done
    # Existing Gemini CLI profiles (only those with an initialized .runtime)
    for pdir in "$BASE/gemini-cli"/*; do
      [ -d "$pdir/.runtime" ] || continue
      target="$pdir/.runtime/.gemini/settings.json"
      sidecar="$pdir/.runtime/.gemini/.mcp-sync-managed.json"
      runtime_with_profile_lock "$pdir" "sync gemini MCP servers" \
        mcp_sync_profile_gemini_locked "$shared_source" "$native_claude" "" "$HOME/.gemini/settings.json" "$target" "$sidecar"
    done
  fi

  printf 'MCP sync completed.\n'
}

mcp_sync_bootstrap() {
  local include_profiles=1 source_override=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --no-profiles) include_profiles=0; shift ;;
      --source)
        [ "$#" -ge 2 ] || abort "Usage: nini-agents mcp bootstrap [--no-profiles] [--source <path>]"
        source_override="$2"; shift 2 ;;
      *) abort "Unknown option for mcp bootstrap: $1" ;;
    esac
  done
  local shared_source
  if [ -n "$source_override" ]; then
    shared_source="$source_override"
  else
    shared_source="$(mcp_sync_shared_source_path)"
  fi
  mcp_sync_run_helper bootstrap \
    "$shared_source" \
    "$HOME/.claude.json" \
    "$HOME/.codex/config.toml" \
    "$BASE" \
    "$include_profiles"
}
