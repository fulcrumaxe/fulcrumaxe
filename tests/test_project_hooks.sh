#!/usr/bin/env bash
# tests/test_project_hooks.sh — the scripts and files a project names under
# "project_hooks" (docs/project-hooks.md): off when not named, a check refuses,
# a report only says so. Runs the real run-pr-tests.sh, routing ledger check and
# shared helpers in throwaway repositories; no gh, no network.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$SRC/tests/helpers/assert.sh"
command -v jq >/dev/null || { echo "test_project_hooks: jq is required" >&2; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/project-hooks-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
export AUTONOMOUS_TEAM_STATE_DIR="$TMP/state" AUTONOMOUS_TEAM_REPO=acme/app
mkdir -p "$TMP/state" "$TMP/bin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/bin/gh"
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

W="$TMP/w"
mkdir -p "$W/scripts/local/day" "$W/.autonomous-team" "$W/apps"
cp -R "$SRC/scripts/lib" "$W/scripts/lib"
cp "$SRC/scripts/run-pr-tests.sh" "$W/scripts/"
cp -R "$SRC/fx_engine" "$W/fx_engine"
echo x >"$W/apps/a.txt"
git -C "$W" init -q -b main
git -C "$W" add -A
git -C "$W" -c user.name=t -c user.email=t@example.invalid commit -qm base
HEAD_SHA="$(git -C "$W" rev-parse HEAD)"
config() { printf '%s\n' "$1" >"$W/.autonomous-team/config.json"; }
hooks() { config "{\"repo\":\"acme/app\",\"project_hooks\":$1}"; }

cat >"$W/scripts/local/router.sh" <<'EOF'
case "$1" in
  route) [ -z "${ROUTE_FAIL:-}" ] || exit 1
         grep '^apps/' "$2" || true
         [ -z "${ROUTE_EXTRA:-}" ] || echo "$ROUTE_EXTRA" ;;
  run) echo "$2" >"$ROUTER_SAW"; cat "$3" >>"$ROUTER_SAW"; exit "${RUN_RC:-0}" ;;
esac
EOF
export ROUTER_SAW="$TMP/saw"

# run_tests <changed path...> — RC, OUT (stderr), JSON (the manifest)
run_tests() {
  printf '%s\n' "$@" >"$TMP/changed"
  rm -f "$TMP/saw" "$TMP/manifest"
  RC=0
  (cd "$W" && bash scripts/run-pr-tests.sh 1 --pr-head-sha "$HEAD_SHA" --changed-files-from "$TMP/changed" \
    --manifest-out "$TMP/manifest") >"$TMP/out" 2>"$TMP/err" || RC=$?
  OUT="$(cat "$TMP/err")"
}
suite_of() { jq -r --arg f "$1" '.routing[] | select(.file == $f) | .suite' "$TMP/manifest"; }

# ── test router ──────────────────────────────────────────────────────────────
config '{"repo":"acme/app"}'
run_tests apps/a.txt
_assert_eq "off: no suite" "null" "$(suite_of apps/a.txt)"

hooks '{"test_router":"scripts/local/router.sh"}'
run_tests apps/a.txt scripts/local/router.sh .autonomous-team/config.json
_assert_eq "router: succeeds ($OUT)" "0" "$RC"
_assert_eq "router: takes the file" "project-router" "$(suite_of apps/a.txt)"
_assert_eq "router: ran the tests of that file only" "$W apps/a.txt" "$(tr '\n' ' ' <"$TMP/saw" | sed 's/ $//')"
_assert_eq "router: not itself" "null" "$(suite_of scripts/local/router.sh)"

RUN_RC=3 run_tests apps/a.txt
_assert_eq "router: its failing tests fail the run" "3" "$RC"

ROUTE_FAIL=1 run_tests apps/a.txt
_assert_eq "router: a failing route refuses" "1 no" "$RC $([[ -f "$TMP/manifest" ]] && echo yes || echo no)"

ROUTE_EXTRA=apps/other.txt run_tests apps/a.txt
_assert_eq "router: claiming a file outside the change refuses" "1" "$RC"

ROUTE_EXTRA=fx_engine/x.py run_tests apps/a.txt fx_engine/x.py
_assert_eq "router: an engine file keeps the engine suite" "pytest" "$(suite_of fx_engine/x.py)"

hooks '{"test_router":"scripts/local/gone.sh"}'
run_tests apps/a.txt
_assert_eq "router: named and missing refuses" "1" "$RC"
_assert_contains "router: says so" "not there" "$OUT"
hooks '{"test_router":"../outside.sh"}'
run_tests apps/a.txt
_assert_eq "router: a path outside the project refuses" "1" "$RC"
config '{'
run_tests apps/a.txt
_assert_eq "router: an unreadable config refuses" "1" "$RC"

# ── report folders ───────────────────────────────────────────────────────────
# shellcheck source=scripts/lib/project-hooks.sh
source "$W/scripts/lib/project-hooks.sh"
printf 'echo "first $FX_SYNC_PUSHED"\nexit 4\n' >"$W/scripts/local/day/1.sh"
printf 'echo second\n' >"$W/scripts/local/day/2.sh"
printf 'sleep 30\n' >"$W/scripts/local/day/3.sh"
day() { RC=0; OUT="$(FX_SYNC_PUSHED=yes ph_run_dir "$W" start_the_day_dir test 2>&1)" || RC=$?; }
hooks '{}'
day
_assert_eq "folder: off when not named" "0 " "$RC $OUT"
hooks '{"start_the_day_dir":"scripts/local/day","timeout_seconds":1}'
day
_assert_eq "folder: a failure does not stop the run" "0" "$RC"
_assert_contains "folder: the variables arrive" "first yes" "$OUT"
_assert_contains "folder: the failure is said" "1.sh failed (exit 4" "$OUT"
_assert_contains "folder: the next one runs" "second" "$OUT"
_assert_contains "folder: the time limit" "3.sh failed (exit 124" "$OUT"
hooks '{"start_the_day_dir":"scripts/local/nothing"}'
day
_assert_contains "folder: named and missing is said" "WARNING" "$OUT"

# ── routing ledger ───────────────────────────────────────────────────────────
# shellcheck source=scripts/lib/gate1-receipt-check.sh
source "$SRC/scripts/lib/gate1-receipt-check.sh"
cat >"$TMP/own.json" <<'EOF'
{"ledger": {"apps/a.sh": "run by hand"}, "patterns": {"notes/*": "documents", "scripts/*": "never"}}
EOF
echo '{"ledger": {}}' >"$TMP/engine.json"
# decide <path> <project ledger> — the state the real receipt check gives
decide() {
  local receipt
  receipt="$(python3 -I - "$1" "$HEAD_SHA" <<'PY'
import json, sys
path, sha = sys.argv[1:]
caller = {"pr": 1, "repo": "acme/app", "pr_head_sha": sha, "tree_root": "/t",
          "gate1_runner_copy": "/r/run-pr-tests.sh", "gate1_containment": "NONE (same-uid)",
          "containment_probes": {k: "NOT-DENIED" for k in
                                 ("gh-credential", "state-dir", "operator-checkout-write", "network")},
          "containment_verdict": "UNCONTAINED",
          "env": {"AUTONOMOUS_TEAM_REPO": "acme/app", "AUTONOMOUS_TEAM_STATE_DIR": "/s",
                  "seed_files": {".autonomous-team/config.json": False, ".autonomous-team/project.json": False}},
          "written_at": "2026-01-01T00:00:00Z", "receipt_path": "/r/receipt.json"}
print(json.dumps({"schema": 1, "caller": caller,
                  "head_reported": {"partial": False, "routing": [{"file": path, "suite": None}],
                                    "tests_run": [], "measured_tree": {"pr_head_sha": sha}}}))
PY
)"
  _g1rc_decide "$receipt" 1 "$HEAD_SHA" "$TMP/engine.json" "Gate 1: N/A" acme/app "$2" 2>/dev/null | head -1
}
_assert_eq "ledger: an exact entry" "ok" "$(decide apps/a.sh "$TMP/own.json")"
_assert_eq "ledger: without the project's file it refuses" "unrouted" "$(decide apps/a.sh "")"
_assert_eq "ledger: a pattern covers a document" "ok" "$(decide notes/x.md "$TMP/own.json")"
_assert_eq "ledger: not a script" "unrouted" "$(decide notes/x.sh "$TMP/own.json")"
_assert_eq "ledger: not under scripts/" "unrouted" "$(decide scripts/x.md "$TMP/own.json")"
_assert_eq "ledger: never a .py file" "unrouted" "$(decide notes/x.py "$TMP/own.json")"
echo '{' >"$TMP/broken.json"
_assert_eq "ledger: a broken one covers nothing" "unrouted" "$(decide apps/a.sh "$TMP/broken.json")"

summary
