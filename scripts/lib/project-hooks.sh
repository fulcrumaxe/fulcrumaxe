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
        if type(value) is not int or not 1 <= value <= 14400:
            raise ValueError("must be a whole number from 1 to 14400")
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

# ph_script <root> <key> — the script a step of the merge names, or nothing when
# not set. 2, with the reason, when it is set and there is no such script.
ph_script() {
  local path rc=0
  path="$(ph_path "$1" "$2")" || rc=$?
  [[ "$rc" -ne 1 ]] || return 0
  if [[ "$rc" -eq 0 && -f "$path" ]]; then
    printf '%s\n' "$path"
    return 0
  fi
  echo "[project-hooks] project_hooks.$2 cannot be used: there is no such script" >&2
  return 2
}

# ph_unlike_main <root> [script...] — says it when the config or those scripts,
# as they count here, are not what the main branch holds (as last fetched).
# Never refuses.
ph_unlike_main() {
  local root="$1" ref file rel differ=""
  shift
  for ref in origin/HEAD origin/main origin/master ""; do
    [[ -z "$ref" ]] || ! git -C "$root" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1 || break
  done
  if [[ -z "$ref" ]]; then
    echo "[project-hooks] the main checkout's config and scripts could not be compared with the main branch" >&2
    return 0
  fi
  for file in "$root/.autonomous-team/config.json" "$@"; do
    rel="${file#"$root"/}"
    [[ -e "$root/$rel" ]] || git -C "$root" cat-file -e "$ref:$rel" 2>/dev/null || continue
    git -C "$root" show "$ref:$rel" 2>/dev/null | cmp -s - "$root/$rel" || differ="$differ $rel"
  done
  [[ -z "$differ" ]] || echo "[project-hooks] in the main checkout, not as on $ref:$differ" >&2
}

# A misspelt name would be passed over in silence.
ph_unknown_keys() {
  python3 -I - "$1/.autonomous-team/config.json" <<'PYEOF' || true
import json
import sys

KNOWN = {"gate1_checker", "merge_gate", "merge_handoff", "post_merge_dir", "routing_ledger",
         "start_the_day_dir", "test_router", "timeout_seconds"}
try:
    with open(sys.argv[1]) as fh:
        named = list(json.load(fh).get("project_hooks") or {})
except Exception:
    sys.exit(0)  # ph_value says what is wrong with the file
for key in named:
    if key not in KNOWN:
        print(f"[project-hooks] WARNING: project_hooks.{key!a} is not a setting and does nothing", file=sys.stderr)
PYEOF
}

# ph_loop_refuses <root> — 0, with the reason, when a loop must not merge: the
# loops go past merge-and-hook.sh, which alone runs a project's merge gate and
# handoff. So also 0 when the settings cannot be read.
ph_loop_refuses() {
  local gate handoff
  ph_unknown_keys "$1"
  if gate="$(ph_script "$1" merge_gate)" && handoff="$(ph_script "$1" merge_handoff)"; then
    ph_unlike_main "$1" ${gate:+"$gate"} ${handoff:+"$handoff"}
    [[ -n "$gate$handoff" ]] || return 1
  fi
  echo "project_hooks.merge_gate or merge_handoff is set or cannot be read; merge with scripts/merge-and-hook.sh"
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

# ph_dir <root> <key> <label> — the folder the key names. 1, and nothing printed,
# when it is not set or cannot be used; the latter is said.
ph_dir() {
  local dir rc=0
  dir="$(ph_path "$1" "$2")" || rc=$?
  [[ "$rc" -ne 1 ]] || return 1
  # "[WARN]" is what the start-of-day summary lists as a problem.
  if [[ "$rc" -ne 0 || ! -d "$dir" ]]; then
    echo "[$3] [WARN] project_hooks.$2 names no folder that can be used; nothing is run for it" >&2
    return 1
  fi
  printf '%s\n' "$dir"
}

ph_run_dir() {
  local root="$1" key="$2" label="$3" dir script rc=0
  dir="$(ph_dir "$root" "$key" "$label")" || return 0
  for script in "$dir"/*.sh; do
    [[ -f "$script" ]] || continue
    rc=0
    ph_run "$root" "$script" </dev/null || rc=$?
    [[ "$rc" -eq 0 ]] || echo "[$label] [WARN] project hook ${script#"$root"/} failed or was not run (exit $rc; 124 = time limit)" >&2
  done
  return 0
}
