#!/usr/bin/env bash
# scripts/lib/project-hooks.sh — the scripts and files a project adds to the
# engine's own steps. See docs/project-hooks.md. Sourced, defines functions only.
#
# Each is named under "project_hooks" in .autonomous-team/config.json, as a path
# inside the project. <root> is always the trusted main checkout, never the tree
# of the pull request being checked.
#
#   ph_value <root> <key>   prints the setting. 0 set, 1 not set, 2 config.json
#                           cannot be read or the value is not usable (reason on
#                           stderr).
#   ph_path <root> <key>    the same, printing the absolute path (it may not
#                           exist: the caller decides what a missing one means).
#   ph_run <root> <script> [args...]   runs it with bash in <root>, time limited.
#   ph_run_dir <root> <key> <label>    bookkeeping: every *.sh in the folder the
#                           key names, in name order. A failure is said and the
#                           next one runs. Never returns non-zero.

_PH_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The trusted main checkout, whose config and files count. Prints nothing and
# returns 1 if it cannot be found.
ph_root() {
  declare -F fx_trusted_main_root >/dev/null || source "$_PH_LIB_DIR/project-root.sh" || return 1
  fx_trusted_main_root
}

ph_value() {
  python3 -I - "$1/.autonomous-team/config.json" "$2" <<'PYEOF'
import json
import os
import sys

path, key = sys.argv[1], sys.argv[2]
if not os.path.exists(path):
    sys.exit(1)
try:
    with open(path) as fh:
        hooks = json.load(fh).get("project_hooks")
    if hooks is None or (isinstance(hooks, dict) and hooks.get(key) is None):
        sys.exit(1)
    value = hooks[key]
    if key == "timeout_seconds":
        if type(value) is not int or not 1 <= value <= 3600:
            raise ValueError("must be a whole number from 1 to 3600")
    elif (not isinstance(value, str) or not value.strip() or os.path.isabs(value)
          or ".." in value.split("/") or not value.isprintable()
          or os.path.normpath(value) == "."):
        raise ValueError("must be a path inside the project")
    else:
        value = os.path.normpath(value)
        root = os.path.realpath(os.path.dirname(os.path.dirname(path)))
        if not os.path.realpath(os.path.join(root, value)).startswith(root.rstrip("/") + "/"):
            raise ValueError("is a link that leaves the project")
except (OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
    print(f"[project-hooks] cannot use project_hooks.{key} in {path}: {exc}", file=sys.stderr)
    sys.exit(2)
print(value)
PYEOF
}

ph_path() {
  local value rc=0
  value="$(ph_value "$1" "$2")" || rc=$?
  [[ "$rc" -eq 0 ]] || return "$rc"
  printf '%s/%s\n' "$1" "$value"
}

# _ph_inside <root> <path> — 0 if the path, links followed, is inside the root.
_ph_inside() {
  python3 -I -c 'import os, sys
root, path = (os.path.realpath(p) for p in sys.argv[1:])
sys.exit(0 if path.startswith(root.rstrip("/") + "/") else 1)' "$1" "$2"
}

# ph_differs <path> <file> — 0 only if the path surely leads neither to the file
# nor to a folder above it, links followed.
ph_differs() {
  python3 -I -c 'import os, sys
path, file = (os.path.realpath(p) for p in sys.argv[1:])
sys.exit(1 if file == path or file.startswith(path.rstrip("/") + "/") else 0)' "$1" "$2"
}

# Exit 126, with the reason, when the script is not run at all.
ph_run() {
  local root="$1" seconds
  shift
  seconds="$(ph_value "$root" timeout_seconds 2>/dev/null)" || seconds=300
  if ! command -v timeout >/dev/null 2>&1; then
    echo "[project-hooks] there is no timeout command, so no project script is run" >&2
    return 126
  fi
  if ! _ph_inside "$root" "$1"; then
    echo "[project-hooks] ${1#"$root"/} is a link that leaves the project, so it is not run" >&2
    return 126
  fi
  (cd "$root" && timeout -k 5 "$seconds" bash "$@")
}

ph_run_dir() {
  local root="$1" key="$2" label="$3" dir script rc=0
  dir="$(ph_path "$root" "$key")" || rc=$?
  [[ "$rc" -ne 1 ]] || return 0
  # "[WARN]" is what the start-of-day summary lists as a problem.
  if [[ "$rc" -ne 0 || ! -d "$dir" ]]; then
    echo "[$label] [WARN] project_hooks.$key names no folder that can be used; nothing was run for it" >&2
    return 0
  fi
  for script in "$dir"/*.sh; do
    [[ -f "$script" ]] || continue
    rc=0
    ph_run "$root" "$script" </dev/null || rc=$?
    [[ "$rc" -eq 0 ]] || echo "[$label] [WARN] project hook ${script#"$root"/} failed or was not run (exit $rc; 124 = time limit)" >&2
  done
  return 0
}
