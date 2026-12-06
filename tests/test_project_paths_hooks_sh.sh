#!/usr/bin/env bash
# tests/test_project_paths_hooks_sh.sh -- the hooks under scripts/hooks take authorisation
# inputs only from the trusted main root, and project data from the project's main checkout
# rather than from the engine dir. Each hook is run the way its caller runs it, under
# `set -euo pipefail` (or the caller's own flags), in a throwaway fixture:
#   layout 1 from the main checkout, layout 1 from a linked worktree,
#   layout 2 from the project, layout 2 from a linked worktree.
# gh is stubbed; nothing here reaches a real repository or the network.
# Run: bash tests/test_project_paths_hooks_sh.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
T="$(readlink -f "$(mktemp -d)")"
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
check() { # name want got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL $1: want [$2] got [$3]"; fi
}
REAL_PY="$(command -v python3)"
mkdir -p "$T/bin" "$T/home" "$T/state"
cat > "$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
# stub: any `gh api ... --jq .head.sha` answers a fixed sha; everything else is empty
echo abcdef1234567890
EOF
cat > "$T/bin/python3" <<EOF
#!/usr/bin/env bash
# stub: the control plane gate answers true; the two post-merge programs only log their argv
for a in "\$@"; do case "\$a" in
  *control_plane.py) echo true; exit 0 ;;
  *red_main_check.py|*cross-file-detector.py) printf '%s\n' "\$*" >> "\$STUB_LOG"; exit 0 ;;
esac; done
exec "$REAL_PY" "\$@"
EOF
chmod +x "$T/bin/gh" "$T/bin/python3"

# --- static: engine-only hooks stay engine-only; project paths come from the library
for f in "$ROOT"/scripts/hooks/*.sh "$ROOT"/scripts/hooks/*.d/*.sh; do
  leak="$(grep -nE '\$\{?REPO_ROOT\}?/\.autonomous-team' "$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
  check "$(basename "$f"): no engine-rooted project path" "" "$leak"
done
for f in engine-agent-start.sh pre-merge.d/cloud-decide.sh; do
  bad="$(grep -nE '"operate"|cloud_spawn_gate "|--repo-root "' "$ROOT/scripts/hooks/$f" | grep -v '^[0-9]*:[[:space:]]*#' | grep -v 'TRUSTED_ROOT' || true)"
  check "$f: operate/cloud gate reads only TRUSTED_ROOT" "" "$bad"
  check "$f: TRUSTED_ROOT is fx_trusted_main_root" 1 \
    "$(grep -c 'fx_trusted_main_root 2>/dev/null)" || TRUSTED_ROOT=""' "$ROOT/scripts/hooks/$f" | awk '{print ($1>0)?1:0}')"
  # no assignment of TRUSTED_ROOT from an engine path, in any spelling (fail open)
  check "$f: TRUSTED_ROOT never falls back to an engine path" "" \
    "$(grep -nE 'TRUSTED_ROOT="?(\$\{?(ENGINE|SCRIPT_DIR|REPO_ROOT)|\$\(cd |\$\(dirname)' "$ROOT/scripts/hooks/$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
  check "$f: unresolved TRUSTED_ROOT is a refusal" 1 \
    "$(grep -c 'if \[\[ -z "\$TRUSTED_ROOT" \]\]' "$ROOT/scripts/hooks/$f" | awk '{print ($1>0)?1:0}')"
done

# --- fixtures ---------------------------------------------------------------
copy_engine() { # dir
  mkdir -p "$1/scripts" "$1/tests/fixtures"
  cp -r "$ROOT/scripts/lib" "$ROOT/scripts/hooks" "$1/scripts/"
  cp "$ROOT/scripts/rotate-team-log.sh" "$1/scripts/" 2>/dev/null || true
  cp -r "$ROOT/fx_engine" "$ROOT/schemas" "$1/" 2>/dev/null
  cp -r "$ROOT/tests/fixtures/engine_agent_hooks" "$1/tests/fixtures/"
}
git_commit_all() { git -C "$1" add -A >/dev/null 2>&1; git -C "$1" -c user.email=a@b -c user.name=t commit -q -m i; }
OPERATE='{"repo": "o/r", "cloud_bridge": {"operate": true}}'
NOOPERATE='{"repo": "o/r", "cloud_bridge": {"operate": false}}'
PAYLOAD="$ROOT/tests/fixtures/engine_agent_hooks/pretooluse-agent.synthetic.json"

# layout 1: the engine tree is the project. Main checkout asks the cloud; the linked worktree's
# own copy of config.json says operate is off (a branch can write anything).
L1="$T/l1"; mkdir -p "$L1/.autonomous-team"; git -C "$L1" init -q
copy_engine "$L1"
printf '%s' "$OPERATE" > "$L1/.autonomous-team/config.json"
printf '{"state_dir": "%s"}' "$T/state-l1" > "$L1/.autonomous-team/project.json"
git_commit_all "$L1"
git -C "$L1" worktree add -q "$T/l1wt" -b wt1 2>/dev/null
printf '%s' "$NOOPERATE" > "$T/l1wt/.autonomous-team/config.json"
# layout 2: project with the engine under .fulcrumaxe/engine, which has no config of its own
L2="$T/l2"; mkdir -p "$L2/.autonomous-team"; git -C "$L2" init -q
printf '{"layout": 2}' > "$L2/.autonomous-team/engine-install.json"
printf '%s' "$OPERATE" > "$L2/.autonomous-team/config.json"
printf '{"state_dir": "%s"}' "$T/state-l2" > "$L2/.autonomous-team/project.json"
printf '.fulcrumaxe/\n' >> "$L2/.git/info/exclude"
git_commit_all "$L2"
copy_engine "$L2/.fulcrumaxe/engine"
git -C "$L2/.fulcrumaxe/engine" init -q   # a separate checkout with its own (different) origin
git -C "$L2" worktree add -q "$T/l2wt" -b wt2 2>/dev/null
ln -s "$L2/.fulcrumaxe" "$T/l2wt/.fulcrumaxe"   # a provisioned worktree sees the same engine
E1="$L1"; E1W="$T/l1wt"; E2="$L2/.fulcrumaxe/engine"

# name | engine dir | cwd
CASES=("l1 main|$E1|$L1" "l1 worktree|$E1W|$T/l1wt" "l2 project|$E2|$L2" "l2 worktree|$E2|$T/l2wt")

# run CMD... in cwd with a clean project environment; extra env as leading VAR=val args
runin() { # cwd [VAR=val...] -- cmd...
  local cwd="$1"; shift
  local -a ev=()
  while [ "$1" != "--" ]; do ev+=("$1"); shift; done; shift
  (cd "$cwd" && env -u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR -u AUTONOMOUS_TEAM_STATE_DIR -u REPO_ROOT \
    HOME="$T/home" GIT_CEILING_DIRECTORIES="$T" PATH="$T/bin:$PATH" STUB_LOG="$T/stub.log" "${ev[@]}" "$@")
}

# --- engine-agent-start: the real PreToolUse invocation (payload on stdin, exit 2 blocks) --
for c in "${CASES[@]}"; do
  IFS='|' read -r name eng cwd <<<"$c"
  rc="$(runin "$cwd" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
    'set -euo pipefail; rc=0; bash "$1" < "$2" >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
    "$eng/scripts/hooks/engine-agent-start.sh" "$PAYLOAD")"
  check "engine-agent-start $name: operate true at the trusted root blocks the spawn" 2 "$rc"
done
# environment that breaks sourcing the path library must not open the gate
BREAK=("FX_ENGINE_DIR=/nonexistent" "FX_LAYOUT=bogus" "FX_PROJECT_ROOT=/nonexistent" "FX_ENGINE_DIR=$T/not-a-dir")
for c in "${CASES[@]}"; do
  IFS='|' read -r name eng cwd <<<"$c"
  for b in "${BREAK[@]}"; do
    rc="$(runin "$cwd" AUTONOMOUS_TEAM_STATE_DIR="$T/state" "$b" -- bash -c \
      'set -euo pipefail; rc=0; bash "$1" < "$2" >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
      "$eng/scripts/hooks/engine-agent-start.sh" "$PAYLOAD")"
    check "engine-agent-start $name with $b: still blocks" 2 "$rc"
    rc="$(runin "$cwd" AUTONOMOUS_TEAM_STATE_DIR="$T/state" "$b" -- bash -c \
      'set -euo pipefail; rc=0; bash "$1" --pr 1 --head-sha abc123 >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
      "$eng/scripts/hooks/pre-merge.d/cloud-decide.sh")"
    check "cloud-decide $name with $b: still refuses" 5 "$rc"
  done
done
# the path library missing altogether: refused, not read from the engine dir
NOLIB="$T/nolib"; mkdir -p "$NOLIB/.autonomous-team"; git -C "$NOLIB" init -q; copy_engine "$NOLIB"
printf '%s' "$NOOPERATE" > "$NOLIB/.autonomous-team/config.json"
rm -f "$NOLIB/scripts/lib/project-root.sh"
rc="$(runin "$NOLIB" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
  'set -euo pipefail; rc=0; bash "$1" < "$2" >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
  "$NOLIB/scripts/hooks/engine-agent-start.sh" "$PAYLOAD")"
check "engine-agent-start: no path library -> refused" 2 "$rc"
rc="$(runin "$NOLIB" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
  'set -euo pipefail; rc=0; bash "$1" --pr 1 --head-sha abc123 >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
  "$NOLIB/scripts/hooks/pre-merge.d/cloud-decide.sh")"
check "cloud-decide: no path library -> refused" 5 "$rc"
# operate off in the trusted root never blocks
OFF="$T/off"; mkdir -p "$OFF/.autonomous-team"; git -C "$OFF" init -q; copy_engine "$OFF"
printf '%s' "$NOOPERATE" > "$OFF/.autonomous-team/config.json"
rc="$(runin "$OFF" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
  'set -euo pipefail; rc=0; bash "$1" < "$2" >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
  "$OFF/scripts/hooks/engine-agent-start.sh" "$PAYLOAD")"
check "engine-agent-start: operate off never blocks" 0 "$rc"

# --- cloud-decide (pre-merge.d): exit 5 = refused, fail closed -----------------------------
for c in "${CASES[@]}"; do
  IFS='|' read -r name eng cwd <<<"$c"
  rc="$(runin "$cwd" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
    'set -euo pipefail; rc=0; bash "$1" --pr 1 --head-sha abc123 >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
    "$eng/scripts/hooks/pre-merge.d/cloud-decide.sh")"
  check "cloud-decide $name: operate true at the trusted root refuses" 5 "$rc"
done
rc="$(runin "$OFF" AUTONOMOUS_TEAM_STATE_DIR="$T/state" -- bash -c \
  'set -euo pipefail; rc=0; bash "$1" --pr 1 --head-sha abc123 >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
  "$OFF/scripts/hooks/pre-merge.d/cloud-decide.sh")"
check "cloud-decide: operate off goes ahead" 0 "$rc"

# --- pr-artifacts: producer and consumer share the project's main checkout -----------------
CONTENT='{"tests_run":[{"command":"pytest -q","exit_code":0,"duration_seconds":3}]}'
for c in "${CASES[@]}"; do
  IFS='|' read -r name eng cwd <<<"$c"
  case "$name" in l1*) main="$L1" ;; *) main="$L2" ;; esac
  rm -rf "$L1/.autonomous-team/pr-artifacts" "$L2/.autonomous-team/pr-artifacts" \
         "$T/l1wt/.autonomous-team/pr-artifacts" "$E2/.autonomous-team/pr-artifacts" "$T/l2wt/.autonomous-team/pr-artifacts" 2>/dev/null
  # as post-agent-hook.sh runs it: sourced, REPO_ROOT = the engine dir, set -uo pipefail
  runin "$cwd" -- bash -c 'set -uo pipefail; REPO_ROOT="$1"; PR=7; ROLE=code-reviewer; _REPO=o/r; CONTENT="$3"
    source "$2"' _ "$eng" "$eng/scripts/hooks/post-agent.d/pr-artifacts.sh" "$CONTENT" >/dev/null 2>&1
  check "pr-artifacts $name: written in the main checkout" 1 \
    "$([ -f "$main/.autonomous-team/pr-artifacts/7/abcdef12.jsonl" ] && echo 1 || echo 0)"
  check "pr-artifacts $name: nothing left in the engine dir or the worktree" "" \
    "$(find "$E2/.autonomous-team" "$T/l1wt/.autonomous-team" -name 'abcdef12.jsonl' 2>/dev/null)"
  got="$(runin "$cwd" -- bash -c 'set -euo pipefail; source "$1"; inject_for_pr 7 abcdef12' _ "$eng/scripts/lib/pr-artifacts.sh" 2>/dev/null)"
  check "pr-artifacts $name: the spawn-side reader sees it" 1 "$(grep -c 'pytest -q' <<<"$got" | awk '{print ($1>0)?1:0}')"
done

# --- verdict-overturn: the evidence ref comes from the project's remote, not the engine's ---
git -C "$L2" -c user.email=a@b -c user.name=t commit -q --allow-empty -m remote-tip
git init -q --bare "$T/l2origin.git"; git -C "$L2" remote add origin "$T/l2origin.git"
git -C "$L2" push -q origin HEAD:refs/heads/main 2>/dev/null
git -C "$E2" -c user.email=a@b -c user.name=t commit -q --allow-empty -m engine-tip
git init -q --bare "$T/engorigin.git"; git -C "$E2" remote add origin "$T/engorigin.git"
git -C "$E2" push -q origin HEAD:refs/heads/main 2>/dev/null
want="$(git -C "$L2" rev-parse HEAD | cut -c1-8)"
engsha="$(git -C "$E2" rev-parse HEAD | cut -c1-8)"
got="$(runin "$L2" -- bash -c 'set -euo pipefail; REPO_ROOT="$1"; source "$2"; _vo_head_sha' _ "$E2" "$E2/scripts/hooks/post-agent.d/verdict-overturn.sh" 2>/dev/null)"
check "verdict-overturn l2: sha from the project's origin" "$want" "$got"
check "verdict-overturn l2: not the engine checkout's origin" 1 "$([ "$got" != "$engsha" ] && echo 1 || echo 0)"

# --- post-merge hooks: the project's merged main checkout is handed to the programs ------
for h in red-main-check cross-file-pattern-check; do
  for c in "${CASES[@]}"; do
    IFS='|' read -r name eng cwd <<<"$c"
    case "$name" in l1*) main="$L1" ;; *) main="$L2" ;; esac
    : > "$T/stub.log"
    # as post-merge-hook.sh's drop-in loop runs it
    rc="$(runin "$cwd" -- bash -c 'set -euo pipefail; rc=0; PR=1 bash "$1" --pr 1 >/dev/null 2>&1 || rc=$?; echo "$rc"' _ \
      "$eng/scripts/hooks/post-merge.d/$h.sh")"
    check "$h $name: exits 0" 0 "$rc"
    check "$h $name: --repo-root is the project's main checkout" 1 \
      "$(grep -c -- "--repo-root $main\$\|--repo-root $main " "$T/stub.log" | awk '{print ($1>0)?1:0}')"
  done
done

# --- state-dir.sh: layout 2 reads the project's project.json, layout 1 is unchanged ------
sd() { runin "$1" -- bash -c 'source "$1" 2>/dev/null; echo "${AUTONOMOUS_TEAM_STATE_DIR:-unset}"' _ "$2/scripts/lib/state-dir.sh"; }
check "state-dir l2 project" "$T/state-l2" "$(sd "$L2" "$E2")"
check "state-dir l2 worktree" "$T/state-l2" "$(sd "$T/l2wt" "$E2")"
check "state-dir l1 main" "$T/state-l1" "$(sd "$L1" "$E1")"
mkdir -p "$T/elsewhere"; git -C "$T/elsewhere" init -q
printf '{"state_dir": "%s"}' "$T/state-else" > "$T/elsewhere/project.json" 2>/dev/null
check "state-dir l1 from an unrelated repo: still the engine's" "$T/state-l1" "$(sd "$T/elsewhere" "$E1")"

echo "hook project paths: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
