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
printf '#!/usr/bin/env bash\ncase "$*" in *pulls*removed*) exit 0 ;; esac\nexit 1\n' >"$TMP/bin/gh"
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
  run) echo "$2" >"$ROUTER_SAW"; cat "$3" >>"$ROUTER_SAW"; sleep "${RUN_SLEEP:-0}"; exit "${RUN_RC:-0}" ;;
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
_assert_contains "uncovered: said" 'no test covers: "scripts/local/router.sh"' "$OUT"
_assert_eq "uncovered: in the manifest" "scripts/local/router.sh" "$(jq -r '.no_test_covers[0]' "$TMP/manifest")"

RUN_RC=3 run_tests apps/a.txt
_assert_eq "router: its failing tests fail the run" "3" "$RC"

RUN_SLEEP=3 RUN_PR_TESTS_PROJECT_TIMEOUT=1 run_tests apps/a.txt
_assert_eq "router time: without the setting the old limit" "124" "$RC"
hooks '{"test_router":"scripts/local/router.sh","timeout_seconds":20}'
RUN_SLEEP=3 RUN_PR_TESTS_PROJECT_TIMEOUT=1 run_tests apps/a.txt
_assert_eq "router time: the trusted config's limit counts when set ($OUT)" "0" "$RC"
hooks '{"test_router":"scripts/local/router.sh","timeout_seconds":1}'
RUN_SLEEP=3 run_tests apps/a.txt
_assert_eq "router time: and it does bound the run" "124" "$RC"
hooks '{"test_router":"scripts/local/router.sh","timeout_seconds":14401}'
run_tests apps/a.txt
_assert_eq "router time: a value over the top refuses" "1" "$RC"
hooks '{"test_router":"scripts/local/router.sh"}'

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
_assert_contains "folder: the failure is said" "1.sh failed or was not run (exit 4" "$OUT"
_assert_contains "folder: the next one runs" "second" "$OUT"
_assert_contains "folder: the time limit" "3.sh failed or was not run (exit 124" "$OUT"
hooks '{"start_the_day_dir":"scripts/local/nothing"}'
day
_assert_contains "folder: named and missing is said" "[WARN]" "$OUT"

# Through the start-of-day summary: a failed script is listed as a problem.
summary_of() {
  printf 'Team Lead — Start the Day\n## 5. Plan staleness check\n%s\n' "$1" >"$TMP/day.log"
  python3 -I "$SRC/scripts/lib/morning_report.py" "$TMP/day.log" --no-sweeps
}
hooks '{"start_the_day_dir":"scripts/local/day","timeout_seconds":1}'
day
_assert_contains "summary: a failing script" "1.sh failed" "$(summary_of "$OUT")"
_assert_not_contains "summary: not reported as none" "Problems: none found" "$(summary_of "$OUT")"
hooks '{"start_the_day_dir":"scripts/local/nothing"}'
day
_assert_contains "summary: a missing folder" "names no folder" "$(summary_of "$OUT")"

# Late in a log full of other problems, it still stands in the summary.
many="$(for i in $(seq 1 12); do echo "  [WARN] something else $i"; done)"
_assert_contains "summary: not cut away by other problems" "names no folder" "$(summary_of "$many"$'\n'"$OUT")"

# The folder run after a merge is looked at by the start of day too.
hooks '{"post_merge_dir":"scripts/local/nothing"}'
said="$(ph_dir "$W" post_merge_dir start-the-day 2>&1)" || true
_assert_contains "summary: a missing post-merge folder" "project_hooks.post_merge_dir names no folder" "$(summary_of "$many"$'\n'"$said")"
_assert_eq "post-merge folder: said once" "1" "$(grep -c '\[WARN\]' <<<"$said")"
hooks '{}'
_assert_eq "post-merge folder: off when not named" "" "$(ph_dir "$W" post_merge_dir start-the-day 2>&1)"
_assert_contains "start of day asks about it" 'ph_dir "$_HOOKS_ROOT" post_merge_dir' "$(cat "$SRC/scripts/start-the-day.sh")"

# No timeout command: a check is refused, a report script is skipped and said.
hooks '{"start_the_day_dir":"scripts/local/day"}'
mkdir -p "$TMP/nt"
for c in bash python3; do ln -sf "$(command -v "$c")" "$TMP/nt/$c"; done
RC=0
OUT="$(PATH="$TMP/nt"; ph_run "$W" "$W/scripts/local/day/2.sh" 2>&1)" || RC=$?
_assert_eq "no timeout: not run" "126" "$RC"
_assert_not_contains "no timeout: nothing ran" "second" "$OUT"

# A link that leaves the project is refused, and so is its target.
echo 'echo outside' >"$TMP/outside.sh"
ln -s "$TMP/outside.sh" "$W/scripts/local/out.sh"
hooks '{"test_router":"scripts/local/out.sh"}'
run_tests apps/a.txt
_assert_eq "link: a router that leaves refuses" "1" "$RC"
ln -s "$TMP/outside.sh" "$W/scripts/local/day/4.sh"
hooks '{"start_the_day_dir":"scripts/local/day","timeout_seconds":1}'
day
_assert_contains "link: in a folder it is said" "4.sh is a link that leaves the project" "$OUT"
_assert_not_contains "link: and not run" $'\noutside' "$OUT"
rm "$W/scripts/local/out.sh" "$W/scripts/local/day/4.sh"
hooks '{"test_router":"./scripts//local/router.sh"}'
run_tests apps/a.txt scripts/local/router.sh
_assert_eq "paths: written oddly, still not itself" "null" "$(suite_of scripts/local/router.sh)"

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
  receipt="$(python3 -I - "$1" "$HEAD_SHA" "${ALSO:-}" <<'PY'
import json, sys
path, sha, also = sys.argv[1:]
caller = {"pr": 1, "repo": "acme/app", "pr_head_sha": sha, "tree_root": "/t",
          "gate1_runner_copy": "/r/run-pr-tests.sh", "gate1_containment": "NONE (same-uid)",
          "containment_probes": {k: "NOT-DENIED" for k in
                                 ("gh-credential", "state-dir", "operator-checkout-write", "network")},
          "containment_verdict": "UNCONTAINED",
          "env": {"AUTONOMOUS_TEAM_REPO": "acme/app", "AUTONOMOUS_TEAM_STATE_DIR": "/s",
                  "seed_files": {".autonomous-team/config.json": False, ".autonomous-team/project.json": False}},
          "written_at": "2026-01-01T00:00:00Z", "receipt_path": "/r/receipt.json"}
print(json.dumps({"schema": 1, "caller": caller,
                  "head_reported": {"partial": False, "routing": [{"file": path, "suite": None}]
                                    + [{"file": f.lstrip("+"), "suite": None if f.startswith("+") else "pytest"}
                                       for f in also.split()],
                                    "tests_run": [], "measured_tree": {"pr_head_sha": sha}}}))
PY
)"
  local says="Gate 1: N/A"
  [[ -z "${ALSO:-}" ]] || says="Gate 1: PASS"
  _g1rc_decide "$receipt" 1 "$HEAD_SHA" "$TMP/engine.json" "$says" acme/app "$2" \
    "$W/.autonomous-team/config.json" 2>/dev/null | head -1
}
_assert_eq "ledger: an exact entry" "ok" "$(decide apps/a.sh "$TMP/own.json")"
_assert_eq "ledger: without the project's file it refuses" "unrouted" "$(decide apps/a.sh "")"
_assert_eq "ledger: a pattern covers a document" "ok" "$(decide notes/x.md "$TMP/own.json")"
_assert_eq "ledger: not a script" "unrouted" "$(decide notes/x.sh "$TMP/own.json")"
_assert_eq "ledger: not under scripts/" "unrouted" "$(decide scripts/x.md "$TMP/own.json")"
_assert_eq "ledger: never a .py file" "unrouted" "$(decide notes/x.py "$TMP/own.json")"
cat >"$TMP/wide.json" <<'EOF'
{"ledger": {"./apps//b.sh": "by hand", "apps/c.sh": null}, "patterns": {"*": "everything", "apps/c*": null}}
EOF
for f in .autonomous-team/config.json .claude/settings.json .github/x.md package.json web/package-lock.json \
  requirements.txt hooks/notes.md scripts/x.json tools/scripts/x.json; do
  _assert_eq "ledger: no pattern covers $f" "unrouted" "$(decide "$f" "$TMP/wide.json")"
done
_assert_eq "ledger: a wide pattern still covers a document" "ok" "$(decide notes/x.md "$TMP/wide.json")"
_assert_eq "ledger: paths are compared tidied" "ok" "$(decide apps/b.sh "$TMP/wide.json")"
_assert_eq "ledger: null is no reason" "unrouted" "$(decide apps/c.sh "$TMP/wide.json")"
# Beside a tested file the others do not stop a merge. The project's config,
# hook files and ledger do.
ALSO=fx_engine/x.sh
for f in README.md tools/x.sh agents/a.md .github/workflows/ci.yml; do
  _assert_eq "beside code: $f only listed" "ok" "$(decide "$f" "")"
done
hooks '{"test_router":"scripts/local/router.sh","post_merge_dir":"ops/after","routing_ledger":"ops/led.json"}'
for f in .autonomous-team/config.json scripts/local/router.sh ops/after/1.sh ops/led.json; do
  _assert_eq "beside code: $f needs cover" "unrouted" "$(decide "$f" "")"
done
ALSO=""
_assert_eq "documents only: as before" "unrouted" "$(decide README.md "")"
# The files of the last engine changes, only their tests counted as tested.
pr_files() {
  local first="$1" f
  shift
  ALSO=""
  for f in "$@"; do [[ "$f" == tests/* ]] && ALSO+=" $f" || ALSO+=" +$f"; done
  decide "$first" ""
  ALSO=""
}
L=scripts/lib
_assert_eq "files of #448" "ok" "$(pr_files docs/dev/repo-root-classification.md engine/manifest.json \
  scripts/check-forbidden-identifiers.sh $L/code-plane-pr.sh $L/plane-build.sh $L/plane-parity.sh $L/plane-scan.sh \
  tests/test_check_forbidden_identifiers.sh tests/test_code_plane_pr.sh tests/test_plane_build.sh)"
_assert_eq "files of #449" "ok" "$(pr_files docs/two-repositories.md engine/manifest.json \
  scripts/check-forbidden-identifiers.sh $L/code-plane-pr.sh $L/plane-build.sh $L/plane-open.sh $L/plane-scan.sh \
  tests/test_plane_build.sh tests/test_plane_open.sh)"
_assert_eq "files of #450" "ok" "$(pr_files docs/two-repositories.md engine/manifest.json \
  scripts/check-pr-dashboard-touched.sh scripts/ci/merge-gate-parity-ledger.json $L/merge-check-only.sh \
  $L/plane-merge-guards.sh scripts/loop-phased-step5.sh scripts/merge-and-hook.sh tests/test_merge_check_only.sh)"
_assert_eq "files of #451" "ok" "$(pr_files docs/project-hooks.md engine/manifest.json \
  $L/gate1-receipt-check.sh $L/plane-parity.sh $L/project-hooks.sh scripts/post-merge-hook.sh \
  scripts/run-pr-tests.sh scripts/start-the-day.sh tests/test_project_hooks.sh)"
_assert_eq "config beside a tested file" "unrouted" "$(pr_files docs/a.md .autonomous-team/config.json tests/test_a.sh)"

# Links are compared by where they lead.
mkdir -p "$W/notes"
ln -s ../scripts/local/router.sh "$W/notes/link.md"
_assert_eq "ledger: a link to a hook is not covered" "unrouted" "$(decide notes/link.md "$TMP/wide.json")"
rm "$W/notes/link.md"
cp "$W/scripts/local/router.sh" "$W/apps/real-router.sh"
ln -s ../../apps/real-router.sh "$W/scripts/local/linked.sh"
hooks '{"test_router":"scripts/local/linked.sh"}'
run_tests apps/a.txt apps/real-router.sh
_assert_eq "router: the target of its link is itself ($OUT)" "project-router null" \
  "$(suite_of apps/a.txt) $(suite_of apps/real-router.sh)"
rm "$W/scripts/local/linked.sh" "$W/apps/real-router.sh"

# A folder above a guarded file is that file: it can be replaced by a link.
hooks '{"test_router":"ops/bin/router.sh"}'
ALSO=fx_engine/x.sh
_assert_eq "beside code: a folder above the router" "unrouted" "$(decide ops/bin "")"
ALSO=""
# guarded <changed path...> — the guarded ones among them
guarded() {
  jq -n '$ARGS.positional | map({file: .})' --args "$@" |
    python3 -I "$SRC/scripts/lib/guarded_files.py" "$W/.autonomous-team/config.json"
}
_assert_eq "guarded: config, folder above, not a neighbour" '[".autonomous-team/config.json", "ops"]' \
  "$(guarded .autonomous-team/config.json ops ops/bin/other.sh opsx)"
hooks '{"post_merge_dir":"ops/after"}'
_assert_eq "shown: quoted, without control or direction marks" '"ops/after/a?b?.sh"' \
  "$(jq -n --arg f $'ops/after/a\rb\u202e.sh' '[{file: $f}]' |
    python3 -I "$SRC/scripts/lib/guarded_files.py" "$W/.autonomous-team/config.json" --shown)"
hooks '{"test_router":"ops/bin/router.sh"}'
# With the project's own test command this line is all there is.
line() {
  local receipt
  receipt="$(jq -n --args '{head_reported: {routing: ($ARGS.positional | map({file: ., suite: "project-tests"}))}}' "$@")"
  GATE1_RECEIPT_JSON_1="$receipt" MERGE_GATE_TEST_MODE=1 GATE1_RECEIPT_HEAD_SHA_1="$HEAD_SHA" \
    GATE1_RECEIPT_PR_BODY_1="Gate 1: PASS" bash -c 'source "$0"; ph_root() { echo "$1"; }
      _g1rc_project_config() { printf "%s" "$W/.autonomous-team/config.json"; }
      gate1_receipt_check 1 acme/app >/dev/null 2>&1; printf "%s" "$GATE1_RECEIPT_CHECK_NOTICE"' \
    "$SRC/scripts/lib/gate1-receipt-check.sh"
}
export W
_assert_eq "notice: said with a project test command" \
  'this change alters what runs on your computer after the merge: "ops/bin/router.sh"' \
  "$(line src/a.py ops/bin/router.sh)"
_assert_eq "notice: not for other files" "" "$(line src/a.py)"
# The merge steps' setting: nothing when unset, refused when the script is missing.
step() { RC=0; OUT="$(bash -c 'source "$0"; ph_script "$1" merge_gate 2>&1' "$SRC/scripts/lib/project-hooks.sh" "$1")" || RC=$?; }
mkdir -p "$TMP/steps/.autonomous-team"
printf '{}' >"$TMP/steps/.autonomous-team/config.json"; step "$TMP/steps"
_assert_eq "a merge step that is not set is nothing" "0 " "$RC $OUT"
printf '{"project_hooks":{"merge_gate":"g.sh"}}' >"$TMP/steps/.autonomous-team/config.json"; step "$TMP/steps"
_assert_eq "one that names no script refuses" "2" "$RC"
: >"$TMP/steps/g.sh"; step "$TMP/steps"
_assert_eq "one that is there is named" "0 $TMP/steps/g.sh" "$RC $OUT"
_assert_eq "notice: an empty list is not a check" \
  "what runs on your computer after the merge was not checked (the receipt lists no changed file)" "$(line)"
_assert_eq "notice: no project folder is not a check" \
  "what runs on your computer after the merge was not checked (the project folder was not found)" \
  "$(bash -c 'source "$0"; _g1rc_project_config() { :; }; GATE1_RECEIPT_CHECK_NOTICE=""
    _g1rc_notice "[{\"file\":\"a\"}]" 2>/dev/null; printf "%s" "$GATE1_RECEIPT_CHECK_NOTICE"' \
    "$SRC/scripts/lib/gate1-receipt-check.sh")"

echo '{' >"$TMP/broken.json"
_assert_eq "ledger: a broken one covers nothing" "unrouted" "$(decide apps/a.sh "$TMP/broken.json")"

summary
