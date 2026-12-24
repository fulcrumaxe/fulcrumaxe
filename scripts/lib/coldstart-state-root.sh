#!/usr/bin/env bash
# scripts/lib/coldstart-state-root.sh — one resolver for the directory a
# coldstart writes a project's state dir into.
#
# Source this, then call `coldstart_state_dir <project-name>`:
#
#   source "$SCRIPT_DIR/lib/coldstart-state-root.sh"
#   STATE_DIR="$(coldstart_state_dir "$PROJECT_NAME")"
#
# Resolution: ${COLDSTART_STATE_ROOT:-$HOME}/.<project-name>-state
#
# Why this exists (D#2317 PR-c). Both coldstart entry points hardcoded
# `$HOME/.<name>-state` with no override, so a test run had no way to
# redirect it. `tests/test_loop_metrics_path.sh` coldstarted a project named
# `test-proj-$$` on every run and then cleaned up `/tmp/${PROJECT_NAME}-state`
# — wrong root, and missing the leading dot — so it never once removed the
# `$HOME/.test-proj-<pid>-state` it actually created. That single suite is
# where 44 of the 75 dead fixture directories on the operator's Fleet page
# came from, at one directory per run, over about eight weeks.
#
# `AUTONOMOUS_TEAM_STATE_DIR` is deliberately NOT consulted here. Coldstart
# treats it as an *output* — it computes the state dir and exports that
# variable to its children so they agree on it. Reading it as an input too
# would make an operator's already-exported value silently redirect a
# coldstart of a *different* project into an existing project's state dir.
# `COLDSTART_STATE_ROOT` is a separate name precisely so the input direction
# and the output direction cannot be confused for each other.
#
# The default is `$HOME`, so operator behaviour is unchanged when the
# variable is unset.

# Root directory that coldstart state dirs are created under.
coldstart_state_root() {
    local root="${COLDSTART_STATE_ROOT:-$HOME}"
    if [[ "$root" != /* ]]; then
        echo "coldstart-state-root.sh: COLDSTART_STATE_ROOT must be an absolute path (got: '$root')" >&2
        return 1
    fi
    printf '%s' "$root"
}

# coldstart_state_dir_check <state dir> <project path> <name>
# Non-zero, saying whose it is and what to type, when the folder holds another
# project's records. A folder is this project's when it is new or empty, when its
# owner-project file names this project, or (records made before that file) when
# this project's own project.json already names it.
coldstart_state_dir_check() {
    python3 - "$1" "$2" "$3" <<'PY'
import json, os, subprocess, sys
state, project, name = sys.argv[1:4]
env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}

def main_checkout(path):
    r = subprocess.run(["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"],
                       capture_output=True, text=True, env=env)
    common = r.stdout.strip()
    return os.path.realpath(os.path.dirname(common) if r.returncode == 0 and os.path.basename(common) == ".git" else path)

def read_json(path):
    try:
        with open(path) as f:
            doc = json.load(f)
    except (OSError, ValueError):
        return {}
    return doc if isinstance(doc, dict) else {}

if not os.path.isdir(state) or not os.listdir(state):
    sys.exit(0)
me = main_checkout(project)
try:
    with open(os.path.join(state, "owner-project")) as f:
        owner = f.readline().strip()
except OSError:
    owner = ""
if owner and os.path.realpath(owner) == me:
    sys.exit(0)
named = read_json(os.path.join(me, ".autonomous-team", "project.json")).get("state_dir")  # fx-engine-owned: the project coldstart was pointed at
mine = isinstance(named, str) and os.path.realpath(os.path.expanduser(named)) == os.path.realpath(state)
if mine and (not owner or not os.path.isdir(owner)):   # not claimed yet, or the project was moved
    sys.exit(0)
who = owner or read_json(os.path.join(state, "project.json")).get("repo") or "a project that cannot be told from its records"
print(f"ERROR: the project name '{name}' is taken: {state} belongs to {who}.\n"
      f"Run coldstart again with another name, for example: --name {name}-2\n"
      f"(If that folder is this project's own, write {me} into {state}/owner-project and run again.)", file=sys.stderr)
sys.exit(1)
PY
}

# Record the project a state dir belongs to (the main checkout of <project path>).
coldstart_state_dir_claim() {
    local common
    common="$(git -C "$2" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common=""
    if [[ "$common" == */.git ]]; then common="${common%/.git}"; else common="$2"; fi
    (cd "$common" && pwd -P) > "$1/owner-project"
}

# Absolute path of the state dir for a project name.
coldstart_state_dir() {
    local name="${1:?coldstart_state_dir: project name required}"
    local root
    root="$(coldstart_state_root)" || return 1
    printf '%s/.%s-state' "$root" "$name"
}
