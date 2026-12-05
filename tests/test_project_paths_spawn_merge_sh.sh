#!/usr/bin/env bash
# tests/test_project_paths_spawn_merge_sh.sh -- the spawn, merge, hook and worktree
# shell scripts take project data from fx_project_root, shared state from the main
# checkout, and authorisation inputs only from the trusted main root.
# Run: bash tests/test_project_paths_spawn_merge_sh.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
check() { # name want got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: want [$2] got [$3]"; fi
}

CONVERTED="pre-spawn-check spawn-agent post-agent-hook post-merge-hook merge-and-hook \
reap-worktrees triage-orphan-diffs sweep-stale-worktrees team-lead-iteration \
loop-phased-step5 subagent-stop-hook"

# --- static: every converted script takes its roots from the library --------
for s in $CONVERTED; do
  f="$ROOT/scripts/$s.sh"
  case "$s" in
    reap-worktrees) want='worktree-registry.sh' ;;   # gets the shared root from the registry library
    *) want='project-root.sh' ;;
  esac
  check "$s names $want" 1 "$(grep -c "$want" "$f" | awk '{print ($1>0)?1:0}')"
  # project data and worktrees are never hung off the engine-rooted REPO_ROOT
  # triage-orphan-diffs reuses the name REPO_ROOT for the project main checkout (its test seam)
  [ "$s" = triage-orphan-diffs ] && continue
  leak="$(grep -nE '\$\{?REPO_ROOT\}?/(\.autonomous-team|\.claude/(agents|worktrees|settings))' "$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
  check "$s: no engine-rooted project path" "" "$leak"
done
for f in "$ROOT/scripts/lib/worktree-registry.sh"; do
  check "worktree-registry: no engine-rooted project path" "" \
    "$(grep -nE '\$\{?_WTR_REPO_ROOT\}?/scripts/' "$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
done

# --- static: the cloud operate switch is a trust read -----------------------
for s in pre-spawn-check merge-and-hook team-lead-iteration loop-phased-step5; do
  f="$ROOT/scripts/$s.sh"
  bad="$(grep -nE '"operate"|CLOUD_MERGE_GATE_ROOT=|cloud_spawn_gate "' "$f" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v 'TRUSTED_ROOT' || true)"
  check "$s: operate/cloud gate reads only TRUSTED_ROOT" "" "$bad"
  check "$s: TRUSTED_ROOT is fx_trusted_main_root" 1 \
    "$(grep -cE '^TRUSTED_ROOT="\$\(fx_trusted_main_root\)"' "$f" | awk '{print ($1>0)?1:0}')"
done
# the role allowlist and the self-observe gate are read from the trusted root too
check "pre-spawn-check: role allowlist from TRUSTED_ROOT" 1 \
  "$(grep -c 'role_allowlist.py" check "$ROLE" "$TRUSTED_ROOT/' "$ROOT/scripts/pre-spawn-check.sh" | awk '{print ($1>0)?1:0}')"
check "pre-spawn-check: no cwd-relative config.json read" "" \
  "$(grep -n "open('.autonomous-team" "$ROOT/scripts/pre-spawn-check.sh" || true)"
# contamination recovery resets only the trusted main checkout
for s in pre-spawn-check post-agent-hook; do
  check "$s: reset gated on fx_project_is_trusted_main" 1 \
    "$(grep -c 'fx_project_is_trusted_main' "$ROOT/scripts/$s.sh" | awk '{print ($1>0)?1:0}')"
done

# --- behaviour: the worktree registry follows the project, not the engine dir
copy_engine() { # dir
  mkdir -p "$1/scripts/lib"
  cp "$ROOT"/scripts/lib/*.sh "$1/scripts/lib/"
  mkdir -p "$1/fx_engine"; cp "$ROOT"/fx_engine/*.py "$1/fx_engine/"
}
git_init() { git -C "$1" init -q; git -C "$1" -c user.email=a@b -c user.name=t commit -q --allow-empty -m i; }
registry() { # engine cwd [env...] -> registry path the library will use
  local eng="$1" cwd="$2"; shift 2
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR -u _WTR_REPO_ROOT GIT_CEILING_DIRECTORIES="$T" "$@" \
    bash -c 'source "$1" >/dev/null 2>&1 || exit 9; echo "$_WTR_REGISTRY"' _ "$eng/scripts/lib/worktree-registry.sh" 2>/dev/null)
}
# layout 2: project with the engine under .fulcrumaxe/engine, project has no scripts/
L2="$T/l2"; mkdir -p "$L2/.autonomous-team" "$L2/sub"; git_init "$L2"
printf '{"layout": 2}' > "$L2/.autonomous-team/engine-install.json"
copy_engine "$L2/.fulcrumaxe/engine"
check "registry layout 2: under the project" "$L2/.autonomous-team/worktrees.json" "$(registry "$L2/.fulcrumaxe/engine" "$L2/sub")"
# layout 1 from a linked worktree: the registry is the main checkout's one
L1="$T/l1"; mkdir -p "$L1/.autonomous-team"; copy_engine "$L1"; git_init "$L1"
git -C "$L1" worktree add -q "$T/l1wt" -b wt 2>/dev/null
mkdir -p "$T/l1wt/.autonomous-team"; copy_engine "$T/l1wt"
check "registry layout 1: main from main"     "$L1/.autonomous-team/worktrees.json" "$(registry "$L1" "$L1")"
check "registry layout 1: worktree cwd -> main" "$L1/.autonomous-team/worktrees.json" "$(registry "$T/l1wt" "$T/l1wt")"
# a preset _WTR_REPO_ROOT (the test seam) still wins
check "registry: preset root wins" "$T/seam/.autonomous-team/worktrees.json" \
  "$(registry "$L1" "$L1" _WTR_REPO_ROOT="$T/seam")"

# --- behaviour: destructive recovery never aims at a work tree that is not the project
other="$T/other"; mkdir -p "$other"; git_init "$other"
git -C "$other" checkout -q -b feature 2>/dev/null
gate() { (cd "$1" && env -u FX_PROJECT_ROOT -u FX_LAYOUT GIT_CEILING_DIRECTORIES="$T" \
  bash -c 'source "$1" || exit 9; fx_project_is_trusted_main && echo yes || echo no' _ "$L1/scripts/lib/project-root.sh" 2>/dev/null); }
check "recovery gate: unrelated repo on a feature branch is not a target" no "$(gate "$other")"
check "recovery gate: the project checkout is"                           yes "$(gate "$L1")"

echo "spawn/merge/hook project paths: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
