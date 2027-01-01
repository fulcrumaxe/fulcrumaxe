#!/usr/bin/env bash
# scripts/lib/gate1-receipt-check.sh — Gate 1 authorization (D#2566 PR-2).
#
# PR-1 made a caller-authored receipt exist. This file is what makes
# `Gate 1: PASS` unreadable as a pass without one — the whole decision
# table lives here, sourced into scripts/lib/two-gate-check.sh, which
# calls it as registration only (its own marker regex is untouched).
#
# Exposes gate1_receipt_check <pr> <repo>.
#   Sets GATE1_RECEIPT_CHECK_STATE (machine-readable — see the list below)
#   and GATE1_RECEIPT_CHECK_REASON (human-readable, quotable in a NACK).
#   Returns 0 to authorize, 1 to reject.
#
# States: ok | absent | malformed | sha_mismatch | runner_copy_in_tree |
#         partial | unrouted | na_but_routed | tests_failed
#
# TRUST BOUNDARY — normative, see D#2566's Spec.
#   Authorization reads `caller` ONLY, and — security review, this PR —
#   that means every VALUE under `caller` and `head_reported` is validated
#   for shape too, not just the key sets. A key-set match that lets an
#   unvalidated value through is not a trust boundary, it is documentation:
#   `routing[].suite: ""` or `false`, and `partial: "true"` or `1`, both
#   used to slip past a `is None` / `is True` identity check and flip a
#   rejection into an authorization. Anything with an unexpected shape is
#   `malformed`, never interpreted permissively.
#
#   caller fields actually EVALUATED for authorization today: pr_head_sha
#   (sha binding, item 15), gate1_runner_copy + tree_root (item 16, and
#   both must now be non-empty absolute paths — an empty value used to
#   skip the check instead of failing it), pr + repo (cross-checked against
#   the arguments this function was called with, not just trusted as
#   written). caller fields RECORDED but NOT evaluated: gate1_containment,
#   containment_probes, containment_verdict, env, written_at, receipt_path.
#   That is a deliberate, Spec-stated position, not an oversight: under
#   `gate1_containment=NONE (same-uid)` the receipt is honesty, not
#   tamper-evidence (D#2566's Spec, carried from the security-expert's own
#   panel comment), and this file does not invent a containment-based gate
#   the Spec never asked for. If a future PR wants to gate on
#   containment_verdict, that is a new decision to write down, not a
#   silent side effect of this one. `head_reported` (routing, tests_run,
#   partial) is read for REJECTION reasons and for the unrouted/N-A
#   classification below, and — as of this fix — for malformed-shape
#   detection; never to grant a pass. Every reject branch below is
#   reachable from `head_reported` alone; every branch that can return
#   "ok" depends only on `caller` having already checked out clean.
#
# UNROUTED vs N/A (D#2566 items 14, 17, 18; the security-expert's main
# finding). No routing arm in run-pr-tests.sh claims scripts/*.sh outside
# two hand-listed registries (orphan-triage, post-merge-hook), so a PR
# touching scripts/lib/two-gate-check.sh routes suite:null — "routing names
# no suite" would authorize a free N/A on the gate's own file:
#   - every null-routed file must appear in scripts/ci/gate1-routing-
#     ledger.json with a non-empty reason, OR the whole PR is rejected as
#     `unrouted` (never as N/A, never silently as a pass) — item 17. Checked
#     when EVERY routing entry is null; a PR that also ran a real suite for
#     some other file is not affected by THIS particular check — its
#     unrouted, non-`.py` files simply went untested, which is a
#     pre-existing, out-of-scope property of run-pr-tests.sh's routing.
#   - a `.py` file is different: it is NEVER eligible for that ledger, full
#     stop, and this check is NOT gated on all-null — a null-routed `.py`
#     file is rejected as `unrouted` even when the same PR also touches a
#     file that routes to a real suite. Gating it on all-null would be
#     defeated by adding one `fx_engine/` file to the same diff — exactly the
#     PR #123 / PR #200 shape this Spec exists to close, one layer up
#     (security review, this PR). run-pr-tests.sh's pytest arm is
#     `fx_engine/*|tests/*.py|*_test.py|test_*.py` — a `.py` module outside
#     those patterns (e.g. anything under scripts/lib/*.py) routes null and
#     runs nothing, and those are exactly the modules most likely to BE the
#     trust boundary. Ledgering one would mint a permanent, documented free
#     pass for it; "no suite covers this" is a defect statement, not a
#     justification.
#   - if every null-routed file clears the check above AND the PR body
#     declares Gate 1 N/A, that is accepted (item 18).
#   - if the PR is NOT all-null (some real suite ran) and the body declares
#     N/A anyway, that is rejected regardless of ledger coverage — item 14,
#     the exact D#2571 shape.
#
# Test-mode overrides (mirrors two-gate-check.sh's TWO_GATE_PR_BODY_<PR>), read
# only with STEP5_TEST_MODE=1 or MERGE_GATE_TEST_MODE=1:
#   GATE1_RECEIPT_PR_BODY_<PR>    PR body text (literal \n for newlines)
#   GATE1_RECEIPT_HEAD_SHA_<PR>   PR's current head sha, skips `gh pr view`
#   GATE1_RECEIPT_JSON_<PR>       the receipt's raw JSON text, skips both
#                                 the state-dir path computation and the
#                                 filesystem read entirely
#   GATE1_RECEIPT_STATE_DIR       overrides AUTONOMOUS_TEAM_STATE_DIR
#                                 resolution for the real (non-JSON-mock)
#                                 path-lookup case

set -uo pipefail

_G1RC_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./gate1-receipt.sh
source "$_G1RC_SCRIPT_DIR/gate1-receipt.sh"

GATE1_RECEIPT_CHECK_REASON=""
GATE1_RECEIPT_CHECK_STATE=""
GATE1_RECEIPT_CHECK_HEAD=""
GATE1_LOOP_HEAD=""

_g1rc_state_dir() {
  # Same source of truth as gate1-invoke.sh's writer: project.json's state_dir.
  # Fail closed: a missing or refusing state-dir.sh must not fall back to the default dir.
  if [[ -z "${GATE1_RECEIPT_STATE_DIR:-}" && -z "${AUTONOMOUS_TEAM_STATE_DIR:-}" ]]; then
    # shellcheck source=scripts/lib/state-dir.sh
    source "$(dirname "${BASH_SOURCE[0]}")/state-dir.sh" || return 1
  fi
  printf '%s' "${GATE1_RECEIPT_STATE_DIR:-${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}}"
}

_g1rc_ledger_path() {
  printf '%s' "${GATE1_RECEIPT_LEDGER_PATH:-$_G1RC_SCRIPT_DIR/../ci/gate1-routing-ledger.json}"
}

# The project's own ledger (project_hooks.routing_ledger in the trusted main
# checkout), added to the engine's. Nothing if there is none; a setting that
# cannot be used is said and counts as none, which only refuses more.
_g1rc_project_ledger() {
  local root path rc=0
  [[ -f "$_G1RC_SCRIPT_DIR/project-hooks.sh" ]] || return 0
  # shellcheck source=scripts/lib/project-hooks.sh
  source "$_G1RC_SCRIPT_DIR/project-hooks.sh"
  root="$(ph_root)" || return 0
  path="$(ph_path "$root" routing_ledger)" || rc=$?
  [[ "$rc" -ne 1 ]] || return 0
  if [[ "$rc" -ne 0 || ! -f "$path" ]]; then
    echo "[gate1-receipt] WARNING: project_hooks.routing_ledger names no file that can be used; only the engine's ledger counts" >&2
    return 0
  fi
  printf '%s' "$path"
}

_g1rc_project_config() {
  local root
  [[ -f "$_G1RC_SCRIPT_DIR/project-hooks.sh" ]] || return 0
  # shellcheck source=scripts/lib/project-hooks.sh
  source "$_G1RC_SCRIPT_DIR/project-hooks.sh" && root="$(ph_root)" || return 0
  printf '%s' "$root/.autonomous-team/config.json"
}

_g1rc_pr_body() {
  local pr="$1" repo="$2" mock="GATE1_RECEIPT_PR_BODY_${pr}"
  if [ -n "${!mock:-}" ]; then
    printf '%b' "${!mock}"
    return 0
  fi
  gh pr view "$pr" --repo "$repo" --json body --jq .body 2>/dev/null || true
}

_g1rc_head_sha() {
  local pr="$1" repo="$2" mock="GATE1_RECEIPT_HEAD_SHA_${pr}"
  if [ -n "${!mock:-}" ]; then
    printf '%s' "${!mock}"
    return 0
  fi
  gh pr view "$pr" --repo "$repo" --json headRefOid --jq .headRefOid 2>/dev/null || true
}

# _g1rc_test_results RECEIPT_JSON — did the tests the receipt records all pass?
# Returns 0 and prints nothing when they did; prints why and returns 1 otherwise.
# Strict: only the number 0 is a pass, with no exception for a test that was
# already failing before the change. A line in the PR body does not change this.
_g1rc_test_results() {
  python3 -I - "$1" <<'PYEOF'
import json
import sys


def _show(value):
    # The command comes from a file the tree under test can influence.
    return "".join(c if c.isprintable() else "?" for c in str(value))[:200]


def problem(receipt):
    head = receipt.get("head_reported") if isinstance(receipt, dict) else None
    if not isinstance(head, dict):
        return "the receipt records no test results"
    tests, routing = head.get("tests_run"), head.get("routing")
    if not isinstance(tests, list) or not isinstance(routing, list):
        return "the receipt records no readable list of tests"
    if head.get("partial") is not False:
        tree = head.get("measured_tree")
        if isinstance(tree, dict) and tree.get("project_gate_changed") is True:
            return "the PR changes its own test command, so no test was run; a person has to merge it"
        if isinstance(tree, dict) and tree.get("project_gate_unreadable") is True:
            return "the project's test command cannot be read, so no test was run"
        return "the test run did not finish"
    for entry in tests:
        if not isinstance(entry, dict):
            return "an entry in the list of tests cannot be read"
        command = _show(entry.get("command", "(command not recorded)"))
        if entry.get("timed_out", False) is not False:
            return f"a test ran out of time: `{command}`"
        if entry.get("ground_lost", False) is not False:
            return f"the tree vanished while a test ran: `{command}`"
        code = entry.get("exit_code")
        if entry.get("skipped", False) is not False:
            return f"a test was skipped and not run: `{command}` ({_show(entry.get('skip_reason', 'no reason recorded'))})"
        if type(code) is not int or code != 0:
            return f"a test failed: `{command}` exited {_show(json.dumps(code))}"
    if not tests and any(isinstance(r, dict) and r.get("suite") is not None for r in routing):
        return "there are tests for the changed files, but none was run"
    return ""


try:
    why = problem(json.loads(sys.argv[1]))
except (IndexError, ValueError, RecursionError):
    why = "the receipt cannot be read"
if why:
    # Compared with the merge base: which tests did not run.
    try:
        missing = [name for entry in json.loads(sys.argv[1])["head_reported"]["tests_run"]
                   for name in (entry.get("baseline") or {}).get("compared", {}).get("not_run", [])]
        if missing:
            why += f"; these passed on the merge base and did not run: {', '.join(_show(n) for n in missing[:10])}"
            why += " ..." if len(missing) > 10 else ""
            if any(str(n).endswith("]") for n in missing):
                why += (" (a parametrize case dropped on purpose counts while its test is still there:"
                        " keep it as pytest.param(..., marks=pytest.mark.skip). Renaming the test helps only"
                        " in a file the gate can read for certain; with a star import, globals or exec, or an"
                        " inherited or decorated class, keep the skip or rename the file)")
    except (AttributeError, KeyError, TypeError, ValueError):
        pass
    print(f"Gate 1: {why}. Fix it and run gate1-invoke.sh again.")
    sys.exit(1)
# A pass against the merge base says what it let through.
for entry in json.loads(sys.argv[1])["head_reported"]["tests_run"]:
    try:
        known = int(entry["baseline"]["compared"]["pr_failing"])
    except (KeyError, TypeError, ValueError):
        continue
    print(f"[gate1-receipt] {known} known failures, 0 new (compared with the merge base)", file=sys.stderr)
PYEOF
}

# _g1rc_decide RECEIPT_JSON PR HEAD_SHA LEDGER_PATH PR_BODY REPO — the
# receipt's raw JSON text is a positional argument, not stdin: `python3 -`
# reads its OWN program from stdin (that's what the heredoc below
# supplies), so stdin has nothing left for the receipt once the
# interpreter starts — passing it as argv is what actually gets the data
# to the script.
# Prints STATE on line 1, REASON on line 2 (and beyond, if the reason
# itself needs more than one line — callers must not assume exactly two
# lines back).
_g1rc_decide() {
  G1RC_LIB="$_G1RC_SCRIPT_DIR" python3 - "$@" <<'PYEOF'
import fnmatch
import json
import os
import posixpath
import re
import sys

sys.path.insert(0, os.environ["G1RC_LIB"])
from guarded_files import Guarded, shown  # noqa: E402

raw, pr, head_sha, ledger_path, pr_body, repo = sys.argv[1:7]
project_ledger_path = sys.argv[7] if len(sys.argv) > 7 else ""
config_file = sys.argv[8] if len(sys.argv) > 8 else ""


def emit(state, reason):
    print(state)
    print(reason)
    sys.exit(0)


try:
    receipt = json.loads(raw)
except Exception as e:
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr} is malformed or unreadable ({e}) "
        "-- never treated as N/A or a pass",
    )

if not isinstance(receipt, dict) or sorted(receipt.keys()) != ["caller", "head_reported", "schema"]:
    got = sorted(receipt.keys()) if isinstance(receipt, dict) else type(receipt).__name__
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr} has top-level keys {got}, "
        "expected exactly caller/head_reported/schema",
    )

caller = receipt.get("caller")
head_reported = receipt.get("head_reported")
if not isinstance(caller, dict) or not isinstance(head_reported, dict):
    emit("malformed", f"Gate 1 receipt for PR #{pr}: caller/head_reported are not both objects")

REQUIRED_CALLER_KEYS = {
    "pr", "repo", "pr_head_sha", "tree_root", "gate1_runner_copy",
    "gate1_containment", "containment_probes", "containment_verdict",
    "env", "written_at", "receipt_path",
}
if sorted(caller.keys()) != sorted(REQUIRED_CALLER_KEYS):
    extra = sorted(set(caller.keys()) - REQUIRED_CALLER_KEYS)
    missing = sorted(REQUIRED_CALLER_KEYS - set(caller.keys()))
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr}: caller key set does not match exactly "
        f"(extra={extra}, missing={missing}) -- a new caller field must be "
        "added to this allowlist deliberately, not discovered by drift",
    )

REQUIRED_HR_KEYS = {"routing", "tests_run", "partial", "measured_tree"}
if sorted(head_reported.keys()) != sorted(REQUIRED_HR_KEYS):
    extra = sorted(set(head_reported.keys()) - REQUIRED_HR_KEYS)
    missing = sorted(REQUIRED_HR_KEYS - set(head_reported.keys()))
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr}: head_reported key set does not match "
        f"exactly (extra={extra}, missing={missing})",
    )

# --- VALUE shape validation, not just key sets (security review, this PR) ---
# A key-set match that lets `partial: "true"` or `routing[].suite: false`
# through is documentation, not a boundary. Every field consulted below is
# validated for shape FIRST; anything unexpected is `malformed`, never
# interpreted permissively toward a pass.

partial = head_reported.get("partial")
if not isinstance(partial, bool):
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr}: head_reported.partial is "
        f"{partial!r} ({type(partial).__name__}), not a real boolean -- "
        "a non-bool value is never treated as false",
    )

routing = head_reported.get("routing")
if not isinstance(routing, list):
    emit(
        "malformed",
        f"Gate 1 receipt for PR #{pr}: head_reported.routing is "
        f"{type(routing).__name__}, not a list",
    )
for _entry in routing:
    if not isinstance(_entry, dict):
        emit(
            "malformed",
            f"Gate 1 receipt for PR #{pr}: a head_reported.routing entry is "
            f"{type(_entry).__name__}, not an object",
        )
    _file = _entry.get("file")
    if not isinstance(_file, str) or not _file:
        emit(
            "malformed",
            f"Gate 1 receipt for PR #{pr}: a head_reported.routing entry has "
            f"no non-empty string 'file' ({_entry.get('file')!r})",
        )
    _suite = _entry.get("suite")
    if _suite is not None and not (isinstance(_suite, str) and _suite.strip()):
        emit(
            "malformed",
            f"Gate 1 receipt for PR #{pr}: head_reported.routing entry for "
            f"{ascii(_file)} has 'suite'={_suite!r} -- must be null or a non-empty "
            "string, never an empty string, a boolean, or a number",
        )

# --- sha binding (item 15): caller-authored, authorizing ---
receipt_sha = caller.get("pr_head_sha")
if receipt_sha != head_sha:
    emit(
        "sha_mismatch",
        f"Gate 1 receipt's pr_head_sha ({receipt_sha}) does not match PR "
        f"#{pr}'s current head ({head_sha}) -- a receipt only ever "
        "authorizes the exact tree it measured",
    )

# --- caller.pr / caller.repo cross-checked against the arguments this
# function was actually called with (security review, "should fix" #4).
# In production the receipt's filename already binds pr+sha; this closes
# the same check on the GATE1_RECEIPT_JSON_<PR> mock path, where nothing
# else binds them at all.
_receipt_pr = caller.get("pr")
if str(_receipt_pr) != str(pr):
    emit(
        "malformed",
        f"Gate 1 receipt's caller.pr ({_receipt_pr!r}) does not match the "
        f"PR being checked (#{pr})",
    )
_receipt_repo = caller.get("repo")
if _receipt_repo != repo:
    emit(
        "malformed",
        f"Gate 1 receipt's caller.repo ({_receipt_repo!r}) does not match "
        f"the repo being checked ({repo!r})",
    )

# --- runner copy outside the tree under test (item 16): caller-authored.
# Both fields must be non-empty absolute paths -- an empty value used to
# skip this check (falsy tree_root) or pass it (falsy runner_copy)
# instead of failing it (security review, "should fix" #5).
import os.path as _p

runner_copy = caller.get("gate1_runner_copy")
tree_root = caller.get("tree_root")
if not isinstance(runner_copy, str) or not runner_copy.startswith("/"):
    emit(
        "malformed",
        f"Gate 1 receipt's caller.gate1_runner_copy ({runner_copy!r}) is not "
        "a non-empty absolute path -- item 16's check cannot be skipped by "
        "leaving this blank",
    )
if not isinstance(tree_root, str) or not tree_root.startswith("/"):
    emit(
        "malformed",
        f"Gate 1 receipt's caller.tree_root ({tree_root!r}) is not a "
        "non-empty absolute path -- item 16's check cannot be skipped by "
        "leaving this blank",
    )
rc_resolved = _p.realpath(runner_copy)
tr_resolved = _p.realpath(tree_root)
if rc_resolved == tr_resolved or rc_resolved.startswith(tr_resolved.rstrip("/") + "/"):
    emit(
        "runner_copy_in_tree",
        f"Gate 1 receipt's gate1_runner_copy ({runner_copy}) resolves inside "
        f"tree_root ({tree_root}) -- the runner copy that ran was the "
        "tree's own, not the caller's",
    )

# --- partial run (item 21): head-influenced, but reportable as a rejection.
# Shape already validated above (real bool); this is the value check.
if partial is True:
    _mt = head_reported.get("measured_tree")
    if isinstance(_mt, dict) and _mt.get("project_gate_unreadable") is True:
        emit(
            "partial",
            "Gate 1: the project's test command in its config.json "
            "cannot be read, so no test was run. gate1-invoke.sh says what is "
            "wrong with it; fix it and commit it",
        )
    if isinstance(_mt, dict) and _mt.get("project_gate_changed") is True:
        emit(
            "partial",
            "Gate 1: the PR changes its own project test command, so no "
            "suite was run and the receipt cannot authorize a pass -- a "
            "person must merge it",
        )
    emit(
        "partial",
        "Gate 1 receipt's head_reported.partial is true -- the run was "
        "killed before completing and cannot authorize a pass",
    )

# --- .py trust-module rule (D#2577, sharpened by security review on this
# PR): applies to EVERY null-routed .py file, independent of what its
# siblings in the same routing list route to. Gating this on "every file
# in the PR routes null" would be defeated by adding one fx_engine/ file to
# the same diff -- the exact PR #123 / PR #200 shape one layer up. Checked
# BEFORE the all-null ledger check below, so a .py file never needs (and
# never gets) ledger cover regardless of its neighbors.
_tree = head_reported.get("measured_tree")
_no_tests = ""
if isinstance(_tree, dict) and _tree.get("project_no_tests") is True:
    _no_tests = (
        ". This project declares no tests: add this key to the project's "
        "config.json, keep the others, commit and push it: "
        '"tests": {"command": ["npm", "test"]}'
    )
    # Always a stop, whatever the files route to: a suite that happens to live in
    # a folder of the same name as an engine one is not the project's test.
    emit("unrouted", "Gate 1: nothing is merged automatically without a test command" + _no_tests)

for _entry in routing:
    if _entry.get("suite") is None and _entry.get("file", "").endswith(".py"):
        emit(
            "unrouted",
            f"Gate 1: {shown(_entry.get('file'))} is a .py module routing to no "
            "suite -- never eligible for scripts/ci/gate1-routing-"
            "ledger.json, and an unrelated file in the same PR routing to "
            "a real suite does not change that" + _no_tests,
        )

# --- unrouted vs N/A, non-.py files (items 14, 17, 18) ---
try:
    with open(ledger_path) as f:
        ledger = json.load(f).get("ledger", {})
    if not isinstance(ledger, dict):
        ledger = {}
except Exception:
    ledger = {}

# The project's own: exact entries as above, and "patterns" (glob to reason) for
# documents and settings only, never anything that can be run.
patterns = {}
if project_ledger_path:
    try:
        with open(project_ledger_path) as f:
            own = json.load(f)
        ledger = {**own.get("ledger", {}), **ledger}
        patterns = dict(own.get("patterns", {}))
    except Exception:
        print("[gate1-receipt] WARNING: the project's routing ledger cannot be read; "
              "only the engine's counts", file=sys.stderr)


def reason_given(why):
    return isinstance(why, str) and bool(why.strip())


def norm(path):
    return posixpath.normpath(path) if path else ""


# What a pattern never covers, whatever it says: what decides how code is built,
# tested, deployed or merged, what steers an agent, any dot path, and the
# project's own hook files and ledger.
MANIFESTS = ("package.json", "package-lock.json", "npm-shrinkwrap.json", "composer.json",
             "composer.lock", "deno.json", "cmakelists.txt", "requirements*.txt",
             "constraints*.txt", "vercel.json", "now.json", "tsconfig*.json", "jsconfig*.json",
             "turbo.json", "nx.json", "angular.json", "lerna.json", "firebase.json",
             "wrangler.json", "app.json", "manifest.json", "renovate.json", "*.config.json")
STEERING_NAMES = ("claude.md", "agents.md", "skill.md")
STEERING_DIRS = ("agents", "skills", "commands", "prompts", "hooks", "scripts", "loop-bootstrap")
# The config, the ledger and every file the config names as a hook.
own_files = Guarded(config_file)
if not own_files.readable:
    patterns = {}
resolved = own_files.resolved


def guarded(path):
    """A dot path, what decides build or merge, agent text, or the project's hooks."""
    parts = path.split("/")
    low = [p.lower() for p in parts]
    return (path.startswith("/") or any(p.startswith(".") for p in parts)
            or low[-1] in STEERING_NAMES
            or any(p in STEERING_DIRS for p in low[:-1])
            or any(fnmatch.fnmatchcase(low[-1], m) for m in MANIFESTS)
            or path in own_files)


def covered_by_pattern(path):
    if (not path.endswith((".md", ".json", ".txt"))
            or guarded(path) or guarded(resolved(path))):
        return False
    return any(reason_given(why) and fnmatch.fnmatchcase(path, norm(glob))
               for glob, why in patterns.items())


ledger = {norm(k): v for k, v in ledger.items()}
null_entries = [r for r in routing if r.get("suite") is None]
real_entries = [r for r in routing if r.get("suite") is not None]
all_null = len(real_entries) == 0

# With no tested file, every file needs cover. Beside a tested one, the others
# are listed and do not stop the merge -- except the project's own config, hook
# files and ledger, which always need cover.
if null_entries:
    paths = [norm(r.get("file", "")) for r in null_entries]
    uncovered = [p for p in paths
                 if not reason_given(ledger.get(p)) and not covered_by_pattern(p)]
    unledgered = [p for p in uncovered if not real_entries or p in own_files]
    if uncovered and not unledgered:
        print("[gate1-receipt] no test covers: " + ", ".join(map(shown, uncovered)), file=sys.stderr)
    if unledgered:
        emit(
            "unrouted",
            f"Gate 1: {shown(unledgered[0])} routes to no suite and is not covered "
            "by scripts/ci/gate1-routing-ledger.json -- unrouted status "
            "never authorizes a merge, whatever the PR body claims" + _no_tests,
        )

gate1_line = re.search(
    r"Gate[ \t]*1[^:\n]*:[ \t]*(PASS(ED)?|N/A|✓)", pr_body, re.IGNORECASE
)
declares_na = bool(gate1_line and gate1_line.group(1).upper().startswith("N/A"))

if not all_null and declares_na:
    r0 = real_entries[0]
    emit(
        "na_but_routed",
        f"Gate 1 declared N/A but routing names suite '{r0.get('suite')}' "
        f"for {shown(r0.get('file'))} -- N/A requires every changed file to route "
        "to no suite",
    )

emit("ok", "authorized")
PYEOF
}

# _g1rc_say <line> — adds a line a person should read before merging.
_g1rc_say() {
  GATE1_RECEIPT_CHECK_NOTICE="${GATE1_RECEIPT_CHECK_NOTICE:+$GATE1_RECEIPT_CHECK_NOTICE; }$1"
  echo "[gate1-receipt] $1" >&2
}

# _g1rc_notice <routing-json> — says so when a changed file in it decides what
# runs on this computer, or when that cannot be worked out.
_g1rc_notice() {
  local altered config not="what runs on your computer after the merge was not checked"
  _g1rc_noticed=1
  config="$(_g1rc_project_config)"
  if [ -z "$config" ]; then
    _g1rc_say "$not (the project folder was not found)"
  elif [ "$1" = "[]" ]; then
    _g1rc_say "$not (the receipt lists no changed file)"
  elif [ -z "$1" ] || ! altered="$(printf '%s' "$1" |
    python3 -I "$_G1RC_SCRIPT_DIR/guarded_files.py" "$config" --shown)"; then
    _g1rc_say "$not (the reason is above)"
  elif [ -n "$altered" ]; then
    _g1rc_say "this change alters what runs on your computer after the merge: $altered"
  fi
}

# _g1rc_removed <pr> <repo> — says which tests the pull request's file list
# shows as deleted or renamed away, whatever receipt there is or is not.
_g1rc_removed() {
  local names removed
  if names="$(source "$_G1RC_SCRIPT_DIR/pr-files.sh" && pr_removed_names "$2" "$1" 2>/dev/null)" &&
     removed="$(printf '%s' "$names" | python3 -I "$_G1RC_SCRIPT_DIR/guarded_files.py" --removed-tests)"; then
    [ -z "$removed" ] || _g1rc_say "this change removes tests: $removed"
  else
    _g1rc_say "which tests this change removes was not checked"
  fi
}

# The same from the pull request's own file list, for when no receipt names them.
_g1rc_notice_from_pr() {
  local names routing=""
  if names="$(source "$_G1RC_SCRIPT_DIR/pr-files.sh" && pr_changed_names "$2" "$1")"; then
    routing="$(printf '%s' "$names" |
      python3 -I -c 'import json, sys; print(json.dumps([{"file": f} for f in sys.stdin.read().split("\n") if f]))')"
  fi
  _g1rc_notice "$routing"
}

gate1_receipt_check() {
  GATE1_RECEIPT_CHECK_NOTICE=""
  local _g1rc_noticed="" _g1rc_rc=0
  _g1rc_check "$@" || _g1rc_rc=$?
  [ -n "$_g1rc_noticed" ] || _g1rc_notice_from_pr "$1" "$2"
  return "$_g1rc_rc"
}

_g1rc_check() {
  GATE1_RECEIPT_CHECK_REASON=""
  GATE1_RECEIPT_CHECK_STATE=""
  GATE1_RECEIPT_CHECK_VOUCHER=""
  local pr="$1" repo="$2" pinned="${3:-}" receipt_path=""

  # GATE1_RECEIPT_* stand in for the receipt, the head and the folder, so outside
  # test mode a value left in the environment does not count, whoever calls.
  if [ "${STEP5_TEST_MODE:-}" != "1" ] && [ "${MERGE_GATE_TEST_MODE:-}" != "1" ]; then
    local _g1rc_var
    for _g1rc_var in "${!GATE1_RECEIPT_@}"; do
      case "$_g1rc_var" in GATE1_RECEIPT_CHECK_*) ;; *) local -x "$_g1rc_var=" ;; esac
    done
  fi

  _g1rc_removed "$pr" "$repo"

  # A caller that merges passes the one commit it is judging. The test-mode
  # stand-in still wins; outside test mode it has been cleared.
  local head_sha body head_mock="GATE1_RECEIPT_HEAD_SHA_$1"
  if [ -n "$pinned" ] && [ -z "${!head_mock:-}" ]; then
    head_sha="$pinned"
  else
    head_sha="$(_g1rc_head_sha "$pr" "$repo")"
  fi
  body="$(_g1rc_pr_body "$pr" "$repo")"
  GATE1_RECEIPT_CHECK_HEAD="$head_sha"  # the commit this verdict is about

  if [ -z "$head_sha" ]; then
    GATE1_RECEIPT_CHECK_STATE="absent"
    GATE1_RECEIPT_CHECK_REASON="could not resolve PR #$pr's current head sha -- cannot locate a receipt without it"
    return 1
  fi

  local receipt_json="" mock_json_var="GATE1_RECEIPT_JSON_${pr}"
  if [ -n "${!mock_json_var:-}" ]; then
    receipt_json="${!mock_json_var}"
  else
    # Validate the sha BEFORE it becomes a path segment on the read side
    # too (security review, "should fix" #6) — gate1_receipt_path's own
    # docstring says callers must call gate1_receipt_validate_sha first;
    # the write side (gate1-invoke.sh) already does, the read side did
    # not. head_sha comes from `gh pr view --json headRefOid` today, so
    # this is defense-in-depth rather than a live traversal, same as the
    # write side's own comment says.
    if ! gate1_receipt_validate_sha "$head_sha"; then
      GATE1_RECEIPT_CHECK_STATE="absent"
      GATE1_RECEIPT_CHECK_REASON="PR #$pr's head sha ($head_sha) does not match ^[0-9a-f]{40}\$ -- refusing to use it as a path segment"
      return 1
    fi
    local state_dir
    if ! state_dir="$(_g1rc_state_dir)"; then
      GATE1_RECEIPT_CHECK_STATE="absent"
      GATE1_RECEIPT_CHECK_REASON="state-dir.sh refused to resolve the project's state_dir for PR #$pr -- refusing to read a receipt from a default dir"
      return 1
    fi
    receipt_path="$(gate1_receipt_path "$state_dir" "$repo" "$pr" "$head_sha" 2>/dev/null || true)"
    if [ -n "$receipt_path" ] && [ -f "$receipt_path" ]; then
      receipt_json="$(cat "$receipt_path")"
    fi
  fi

  if [ -z "$receipt_json" ]; then
    GATE1_RECEIPT_CHECK_STATE="absent"
    GATE1_RECEIPT_CHECK_REASON="$(_g1rc_unpushed "")Gate 1 receipt absent for PR #$pr: $(_g1rc_run_line "$pr" "$repo")"
    return 1
  fi

  # Said whatever the verdict: a project's own test command takes every file,
  # so for its guarded files this line is all there is.
  # A receipt the engine did not write need not list the files, so for it (and
  # one without a list) gate1_receipt_check asks the pull request afterwards.
  local routing
  routing="$(printf '%s' "$receipt_json" |
    python3 -I -c 'import json, sys
r = json.load(sys.stdin)
"source" in r or print(json.dumps(r["head_reported"]["routing"]))' 2>/dev/null)"
  [ -z "$routing" ] || _g1rc_notice "$routing"

  # A receipt the engine did not write: only the project's own checker can vouch
  # for it, and without one it is refused below as before.
  if [[ -f "$_G1RC_SCRIPT_DIR/gate1-checker.sh" ]] && source "$_G1RC_SCRIPT_DIR/gate1-checker.sh" \
      && _g1x_has_source "$receipt_json"; then
    local root="" checker="" rc=1
    if source "$_G1RC_SCRIPT_DIR/project-hooks.sh" && root="$(ph_root)"; then
      rc=0
      checker="$(ph_path "$root" gate1_checker)" || rc=$?
    fi
    if [[ "$rc" -eq 0 ]]; then
      g1x_check "$root" "$checker" "$pr" "$repo" "$head_sha" "$receipt_path" "$receipt_json" "$body"
      return
    elif [[ "$rc" -ne 1 ]]; then
      GATE1_RECEIPT_CHECK_STATE="checker_refused"
      GATE1_RECEIPT_CHECK_REASON="Gate 1: project_hooks.gate1_checker cannot be used, so PR #$pr's receipt is refused"
      return 1
    fi
  fi

  local ledger_path result state reason
  ledger_path="$(_g1rc_ledger_path)"
  result="$(_g1rc_decide "$receipt_json" "$pr" "$head_sha" "$ledger_path" "$body" "$repo" "$(_g1rc_project_ledger)" "$(_g1rc_project_config)")"
  state="$(printf '%s\n' "$result" | sed -n '1p')"
  reason="$(printf '%s\n' "$result" | sed -n '2,$p')"

  # A receipt that is in order still has to record that the tests passed.
  if [ "$state" = "ok" ] && ! reason="$(_g1rc_test_results "$receipt_json")"; then
    state="tests_failed"
    reason="${reason:-Gate 1: the recorded test results could not be checked}"
  fi

  GATE1_RECEIPT_CHECK_STATE="$state"
  GATE1_RECEIPT_CHECK_REASON="$reason"
  [ "$state" = "ok" ] && return 0
  # In a two-repository project the cause can simply be an unpushed test command
  # ("routes to no suite"): then the push comes first.
  local unpushed=""
  [ "$state" = "tests_failed" ] || unpushed="$(_g1rc_unpushed "")"
  [ -z "$unpushed" ] || GATE1_RECEIPT_CHECK_REASON="$unpushed$(_g1rc_run_line "$pr" "$repo")
$reason"
  return 1
}

# _g1rc_run_line <pr> <repo> — who records a test run, and the command as it can be run.
_g1rc_run_line() {
  printf 'no test run is recorded for this commit. The Team Lead runs it once, after review and green CI (it runs this pull request'\''s code on your computer), then the merge step again.\n  Run: bash %q --pr %s%s' \
    "$(dirname "$_G1RC_SCRIPT_DIR")/gate1-invoke.sh" "$1" "$(_g1rc_plane_flag "$2")"
}

# _g1rc_plane_flag <repo> — " --plane discussion" when <repo> is the Discussion
# repository and not the code one: without it gate1-invoke.sh takes the code one.
_g1rc_plane_flag() {
  (
    source "$(dirname "${BASH_SOURCE[0]}")/repo-resolve.sh" >/dev/null 2>&1 || exit 0
    code="$(_resolve_code_repo 2>/dev/null)" || exit 0
    disc="$(_resolve_discussion_repo 2>/dev/null)" || exit 0
    [ "${1,,}" != "${disc,,}" ] || [ "${1,,}" = "${code,,}" ] || printf ' --plane discussion'
  )
  return 0
}

# _g1rc_unpushed <project_root> — in a two-repository project that has not
# pushed its settings, the line that says so and how (then "run gate 1 again").
_g1rc_unpushed() {
  local lib root="$1" line
  lib="$(dirname "${BASH_SOURCE[0]}")"
  if [ -z "$root" ]; then
    root="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$lib/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || root=""
  fi
  [ -n "$root" ] && [ -f "$lib/two_repo_gate.py" ] || return 0
  line="$(python3 -I "$lib/two_repo_gate.py" missing "$root" 2>/dev/null)" || return 0
  [ -z "$line" ] || printf '%s\nThen run gate1-invoke.sh again. ' "$line"
}

# _g1rc_no_test_command <project_root> — 0 for an installed project that has no
# test command, neither set nor detected. An unresolved project is not that.
_g1rc_no_test_command() {
  local lib root="$1"
  lib="$(dirname "${BASH_SOURCE[0]}")"
  if [ -z "$root" ]; then
    root="$(unset FX_ENGINE_DIR FX_PROJECT_ROOT FX_LAYOUT; source "$lib/project-root.sh" 2>/dev/null && fx_trusted_main_root 2>/dev/null)" || root=""
  fi
  [ -n "$root" ] || return 1
  [ "$(python3 -I "$lib/project_test_command.py" "$root" state 2>/dev/null)" = "none" ]
}

# gate1_loop_refuses <pr> <repo> [project_root] — for the loop's merge paths,
# which otherwise take a PR on its labels. Returns 0 to refuse, with the reason
# in GATE1_RECEIPT_CHECK_REASON. Returns 1 to let the merge go on, with the
# commit that was checked in GATE1_LOOP_HEAD: the merge must be pinned to it.
# The receipt is judged by gate1_receipt_check, the same check the merge
# wrapper makes. Not to be called in a subshell.
gate1_loop_refuses() {
  GATE1_RECEIPT_CHECK_REASON=""
  GATE1_LOOP_HEAD=""
  local pr="$1" repo="$2" root="${3:-}"
  # GATE1_RECEIPT_* stand in for the receipt, the head and the folder. A loop
  # merges on its own, so outside test mode it does not see them: an empty local
  # hides whatever the environment holds, here and in everything called below.
  if [ "${STEP5_TEST_MODE:-}" != "1" ]; then
    local _g1rc_var
    # Not compgen: a bash built without completion has none.
    for _g1rc_var in "${!GATE1_RECEIPT_@}"; do
      case "$_g1rc_var" in
        GATE1_RECEIPT_CHECK_*) ;;
        *)
          if ! local -x "$_g1rc_var=" || [ -n "${!_g1rc_var}" ]; then
            GATE1_RECEIPT_CHECK_REASON="Gate 1: $_g1rc_var is set in the environment and cannot be cleared, so nothing is merged"
            return 0
          fi
          ;;
      esac
    done
  fi
  if _g1rc_no_test_command "$root"; then
    GATE1_RECEIPT_CHECK_REASON='Gate 1: this project has no test command, so nothing is merged automatically. Add "tests": {"command": ["npm", "test"]} (your own command) to config.json in the project'\''s .autonomous-team folder, commit it and push it'
    GATE1_RECEIPT_CHECK_REASON="$(_g1rc_unpushed "$root")$GATE1_RECEIPT_CHECK_REASON"
    return 0
  fi
  # Without the line about what runs after the merge: the merge check that
  # follows a pass says it.
  if ! _g1rc_check "$pr" "$repo"; then
    if [ "$GATE1_RECEIPT_CHECK_STATE" = "absent" ] && gate1_receipt_validate_sha "$GATE1_RECEIPT_CHECK_HEAD"; then
      GATE1_RECEIPT_CHECK_REASON="Gate 1: $(_g1rc_run_line "$pr" "$repo")"
    fi
    return 0
  fi
  if ! gate1_receipt_validate_sha "$GATE1_RECEIPT_CHECK_HEAD"; then
    GATE1_RECEIPT_CHECK_REASON="Gate 1: the PR's current head cannot be read, so the merge cannot be tied to the tested commit"
    return 0
  fi
  GATE1_LOOP_HEAD="$GATE1_RECEIPT_CHECK_HEAD"
  if [ -n "${GATE1_RECEIPT_CHECK_VOUCHER:-}" ] && declare -F ci_write_audit >/dev/null; then
    ci_write_audit gate1_external_checker "$pr" "$GATE1_LOOP_HEAD" "" "" "$GATE1_RECEIPT_CHECK_VOUCHER" || true
  fi
  return 1
}
