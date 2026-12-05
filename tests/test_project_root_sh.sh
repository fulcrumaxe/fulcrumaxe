#!/usr/bin/env bash
# tests/test_project_root_sh.sh -- scripts/lib/project-root.sh against
# fx_engine/project_paths.py: both layouts, agreement with the Python accessor,
# env-immunity of the trust root, and one converted script end to end.
# Run: bash tests/test_project_root_sh.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
check() { # name want got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: want [$2] got [$3]"; fi
}

copy_engine() { # dir
  mkdir -p "$1/scripts/lib" "$1/fx_engine"
  cp "$ROOT/scripts/lib/fx-paths.sh" "$ROOT/scripts/lib/project-root.sh" "$1/scripts/lib/"
  cp "$ROOT"/fx_engine/*.py "$1/fx_engine/"
}
git_init() { git -C "$1" init -q; git -C "$1" -c user.email=a@b -c user.name=t commit -q --allow-empty -m i; }

# layout 1: the engine tree is the project
L1="$T/l1"; mkdir -p "$L1/sub"; copy_engine "$L1"; git_init "$L1"
# layout 2: project with the engine under .fulcrumaxe/engine
L2="$T/l2"; mkdir -p "$L2/.autonomous-team" "$L2/sub"; git_init "$L2"
printf '{"layout": 2}' > "$L2/.autonomous-team/engine-install.json"
copy_engine "$L2/.fulcrumaxe/engine"
# layout 2 whose engine dir is missing
L2B="$T/l2bad"; mkdir -p "$L2B/.autonomous-team"; git_init "$L2B"
printf '{"layout": 2}' > "$L2B/.autonomous-team/engine-install.json"
copy_engine "$T/l2bad_engine"

sh_root() { # lib cwd [env...]
  local lib="$1" cwd="$2"; shift 2
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR GIT_CEILING_DIRECTORIES="$T" "$@" \
    bash -c 'source "$1" || exit 9; fx_project_root' _ "$lib/scripts/lib/project-root.sh" 2>/dev/null)
}
py_root() { # engine cwd [env...]
  local eng="$1" cwd="$2"; shift 2
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR GIT_CEILING_DIRECTORIES="$T" "$@" \
    python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from fx_engine import project_paths as p; print(p.root())' "$eng" 2>/dev/null)
}

# --- project root: shell answers what Python answers --------------------
check "l1 cwd=root"      "$(py_root "$L1" "$L1")"      "$(sh_root "$L1" "$L1")"
check "l1 cwd=sub"       "$(py_root "$L1" "$L1/sub")"  "$(sh_root "$L1" "$L1/sub")"
check "l1 cwd=sub value" "$L1" "$(sh_root "$L1" "$L1/sub")"
mkdir -p "$T/outside"
check "l1 no repo -> engine dir" "$L1" "$(sh_root "$L1" "$T/outside")"
check "l1 no repo agrees"        "$(py_root "$L1" "$T/outside")" "$(sh_root "$L1" "$T/outside")"
check "l1 FX_PROJECT_ROOT"       "$L2" "$(sh_root "$L1" "$T/outside" FX_PROJECT_ROOT="$L2" FX_LAYOUT=1)"
check "l2 cwd=project"   "$L2" "$(sh_root "$L2/.fulcrumaxe/engine" "$L2")"
check "l2 cwd=sub"       "$L2" "$(sh_root "$L2/.fulcrumaxe/engine" "$L2/sub")"
check "l2 agrees"        "$(py_root "$L2/.fulcrumaxe/engine" "$L2/sub")" "$(sh_root "$L2/.fulcrumaxe/engine" "$L2/sub")"
# layout 2 data is NOT under the engine dir (the bug this library removes)
got="$(sh_root "$L2/.fulcrumaxe/engine" "$L2")"
case "$got" in "$L2/.fulcrumaxe/engine"*) check "l2 not engine" "no" "yes" ;; *) check "l2 not engine" ok ok ;; esac
# layout 2 outside any project (layout undetermined): same answer as Python
check "l2 no project agrees" "$(py_root "$L2/.fulcrumaxe/engine" "$T/outside")" "$(sh_root "$L2/.fulcrumaxe/engine" "$T/outside")"
# layout 2 forced but no project: an error, never a silent engine-dir answer
sh_root "$L2/.fulcrumaxe/engine" "$T/outside" FX_LAYOUT=2 >/dev/null; rc=$?
check "l2 forced, no project fails" 1 "$rc"
check "l2 forced, no project py raises" "" "$(py_root "$L2/.fulcrumaxe/engine" "$T/outside" FX_LAYOUT=2)"
# layout 2 with an engine dir that is not the library's tree
sh_root "$T/l2bad_engine" "$L2B" >/dev/null; rc=$?
check "l2 mismatched engine fails" 1 "$rc"

# --- trust root: no environment variable or cwd can move it -------------
trusted() { # lib cwd [env...]
  local lib="$1" cwd="$2"; shift 2
  (cd "$cwd" && env "$@" bash -c 'source "$1" || exit 9; fx_trusted_main_root' _ "$lib/scripts/lib/project-root.sh" 2>/dev/null)
}
py_trusted() { # engine cwd [env...]
  local eng="$1" cwd="$2"; shift 2
  (cd "$cwd" && env "$@" python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from fx_engine import project_paths as p; print(p.trusted_main_root())' "$eng" 2>/dev/null)
}
base="$(trusted "$L1" "$L1")"
check "l1 trusted is the engine checkout" "$L1" "$base"
check "trusted agrees with python (l1)" "$(py_trusted "$L1" "$L1")" "$base"
EVIL="$T/evil"; mkdir -p "$EVIL/.autonomous-team"; git_init "$EVIL"
check "trusted ignores AUTONOMOUS_TEAM_REPO_ROOT" "$base" "$(trusted "$L1" "$L1" AUTONOMOUS_TEAM_REPO_ROOT="$EVIL")"
check "trusted ignores FX_PROJECT_ROOT"           "$base" "$(trusted "$L1" "$L1" FX_PROJECT_ROOT="$EVIL")"
check "trusted ignores FX_LAYOUT"                 "$base" "$(trusted "$L1" "$L1" FX_LAYOUT=2)"
check "trusted ignores FX_ENGINE_DIR"             "$base" "$(trusted "$L1" "$L1" FX_ENGINE_DIR="$EVIL")"
check "trusted ignores GIT_DIR"                   "$base" "$(trusted "$L1" "$L1" GIT_DIR="$EVIL/.git")"
check "trusted ignores GIT_WORK_TREE"             "$base" "$(trusted "$L1" "$L1" GIT_WORK_TREE="$EVIL")"
check "trusted ignores GIT_CONFIG_COUNT core.worktree" "$base" "$(trusted "$L1" "$L1" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$EVIL")"
check "trusted ignores GIT_CEILING_DIRECTORIES"       "$base" "$(trusted "$L1" "$L1" GIT_CEILING_DIRECTORIES="$L1")"
check "trusted ignores GIT_INDEX_FILE"                "$base" "$(trusted "$L1" "$L1" GIT_INDEX_FILE="$EVIL/index")"
# engine in a repo subdirectory: the trust root is the repo, and env that steers
# git discovery (a ceiling at the repo, core.worktree via GIT_CONFIG_*) must not
# change that. These differ from the old three-variable scrub; the L1 cases above
# do not (git ignores them when the engine is the repo root).
SR="$T/sr"; mkdir -p "$SR"; git_init "$SR"; copy_engine "$SR/eng"
check "subdir engine trusted is the repo"         "$SR" "$(trusted "$SR/eng" "$SR/eng")"
check "subdir trusted ignores GIT_CEILING_DIRECTORIES" "$SR" "$(trusted "$SR/eng" "$SR/eng" GIT_CEILING_DIRECTORIES="$SR")"
check "subdir trusted ignores GIT_CONFIG core.worktree" "$SR" "$(trusted "$SR/eng" "$SR/eng" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$EVIL")"
check "trusted ignores the cwd"                   "$base" "$(trusted "$L1" "$EVIL")"
# layout 2: the trust root is the project's main checkout, not the engine dir
check "l2 trusted is the project"  "$L2" "$(trusted "$L2/.fulcrumaxe/engine" "$EVIL" FX_PROJECT_ROOT="$EVIL" AUTONOMOUS_TEAM_REPO_ROOT="$EVIL")"
check "l2 trusted agrees with python" "$(py_trusted "$L2/.fulcrumaxe/engine" "$EVIL")" "$(trusted "$L2/.fulcrumaxe/engine" "$EVIL")"
# a linked worktree of the engine still answers the main checkout
git -C "$L1" worktree add -q "$T/l1wt" -b wt 2>/dev/null
mkdir -p "$T/l1wt/scripts/lib" ; cp "$ROOT/scripts/lib/fx-paths.sh" "$ROOT/scripts/lib/project-root.sh" "$T/l1wt/scripts/lib/"
check "worktree engine -> main checkout" "$L1" "$(trusted "$T/l1wt" "$T/l1wt")"

# --- shared state: fx_main_root, and the destructive-git gate ------------
main_of() { # lib cwd [env...]
  local lib="$1" cwd="$2"; shift 2
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR GIT_CEILING_DIRECTORIES="$T" "$@" \
    bash -c 'source "$1" || exit 9; fx_main_root' _ "$lib/scripts/lib/project-root.sh" 2>/dev/null)
}
is_trusted_main() { # lib cwd [env...] -> prints yes/no
  local lib="$1" cwd="$2"; shift 2
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR GIT_CEILING_DIRECTORIES="$T" "$@" \
    bash -c 'source "$1" || exit 9; if fx_project_is_trusted_main; then echo yes; else echo no; fi' _ "$lib/scripts/lib/project-root.sh" 2>/dev/null)
}
check "main root: project main from main"     "$L1" "$(main_of "$L1" "$L1")"
check "main root: worktree cwd -> main"       "$L1" "$(main_of "$L1" "$T/l1wt")"
check "main root: layout 2 -> project"        "$L2" "$(main_of "$L2/.fulcrumaxe/engine" "$L2/sub")"
check "main root: FX_PROJECT_ROOT in a worktree -> its main" "$L1" "$(main_of "$L1" "$T/outside" FX_PROJECT_ROOT="$T/l1wt")"
check "main root: forced layout 2 outside a project fails" "" "$(main_of "$L2/.fulcrumaxe/engine" "$T/outside" FX_LAYOUT=2)"
check "trusted-main gate: own checkout"        yes "$(is_trusted_main "$L1" "$L1")"
check "trusted-main gate: unrelated repo cwd"  no  "$(is_trusted_main "$L1" "$EVIL")"
check "trusted-main gate: linked worktree"     no  "$(is_trusted_main "$L1" "$T/l1wt")"
check "trusted-main gate: layout 2 project"    yes "$(is_trusted_main "$L2/.fulcrumaxe/engine" "$L2/sub")"
check "trusted-main gate: FX_PROJECT_ROOT cannot aim it at another repo" no "$(is_trusted_main "$L1" "$L1" FX_PROJECT_ROOT="$EVIL")"

# --- a converted script: layout 1 keeps its data at <engine>/.autonomous-team,
# layout 2 puts it under the project root ---------------------------------
run_feed() { # lib cwd
  local lib="$1" cwd="$2"
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR -u AUTONOMOUS_TEAM_STATE_DIR GIT_CEILING_DIRECTORIES="$T" \
    bash -c 'source "$1" || exit 9; echo "$(fx_project_root)/.autonomous-team/agent-feed.jsonl"' _ "$lib/scripts/lib/project-root.sh")
}
check "feed path l1" "$L1/.autonomous-team/agent-feed.jsonl" "$(run_feed "$L1" "$L1")"
check "feed path l2" "$L2/.autonomous-team/agent-feed.jsonl" "$(run_feed "$L2/.fulcrumaxe/engine" "$L2")"

# the converted scripts source the helper and name no engine-rooted state path
leak="$(grep -lE '\$\{?REPO_(ROOT|DIR)\}?/\.autonomous-team' "$ROOT"/scripts/agent-feed-append.sh "$ROOT"/scripts/start-dashboard.sh "$ROOT"/scripts/loop-watchdog.sh || true)"
check "no engine-rooted .autonomous-team path in converted scripts" "" "$leak"

echo "project-root.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
