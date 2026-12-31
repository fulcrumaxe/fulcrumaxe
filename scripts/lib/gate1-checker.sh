#!/usr/bin/env bash
# scripts/lib/gate1-checker.sh — a Gate 1 receipt the engine did not write (it
# has a "source"), judged by the project's own checker (docs/project-hooks.md,
# "gate1_checker"). Sourced by gate1-receipt-check.sh, defines functions only.
#
# Without the setting nothing here applies: such a receipt is refused as it
# always was. With it, the engine's own rules still hold, and the checker, run
# again at every check, has to answer for exactly this pull request, head, base
# and receipt file.

# _g1x_has_source <receipt-json> — 0 if it is an object with a "source" key.
_g1x_has_source() {
  python3 -I -c 'import json,sys
r = json.loads(sys.argv[1])
sys.exit(0 if isinstance(r, dict) and "source" in r else 1)' "$1" 2>/dev/null
}

# _g1x_receipt <receipt-json> <pr> <repo> <head> <body> — the engine's own rules
# on the receipt and the PR body. Prints the source; on refusal a reason, exit 1.
_g1x_receipt() {
  python3 -I - "$@" <<'PY'
import json, re, sys

raw, pr, repo, head, body = sys.argv[1:6]


def no(why):
    print(why)
    sys.exit(1)


def partial(value):
    if isinstance(value, dict):
        return value.get("partial", False) is not False or any(map(partial, value.values()))
    return isinstance(value, list) and any(map(partial, value))


receipt = json.loads(raw)
source, caller = receipt.get("source"), receipt.get("caller")
if not isinstance(source, str) or not re.fullmatch(r"[A-Za-z0-9_+.-]{1,64}", source):
    no("its source is not a plain name")
if not isinstance(caller, dict) or (str(caller.get("pr")), caller.get("repo"), caller.get("pr_head_sha")) != (pr, repo, head):
    no("it is not for this pull request, repository and head")
if partial(receipt):
    no("it records a partial run")
if re.search(r"Gate[ \t]*1[^:\n]*:[ \t]*N/A", body, re.IGNORECASE):
    no("the pull request says Gate 1 N/A, but a test run is recorded")
print(source)
PY
}

# _g1x_answer <output-file> <repo> <pr> <head> <base> <receipt> — 0 only if the
# checker's whole output is one object with these values and "ok": true.
_g1x_answer() {
  python3 -I - "$@" <<'PY'
import json, sys

path, repo, pr, head, base, receipt = sys.argv[1:7]


def once(items):
    if len({k for k, _ in items}) != len(items):
        raise ValueError("a key twice")
    return dict(items)


with open(path, encoding="utf-8") as f:
    said = json.load(f, object_pairs_hook=once)
ok = (
    isinstance(said, dict)
    and set(said) == {"ok", "repo", "pr", "head_sha", "base_sha", "receipt"}
    and said["ok"] is True
    and type(said["pr"]) in (int, str)
    and (said["repo"], str(said["pr"]), said["head_sha"], said["base_sha"], said["receipt"])
    == (repo, pr, head, base, receipt)
)
sys.exit(0 if ok else 1)
PY
}

# g1x_check <root><checker-path> <pr> <repo> <head> <receipt-path> <receipt-json> <body>
# Sets GATE1_RECEIPT_CHECK_STATE, _REASON and, on success, _VOUCHER.
g1x_check() {
  local root="$1" checker="$2" pr="$3" repo="$4" head="$5" path="$6" json="$7" body="$8"
  local name="${2#"$1"/}" source pull base out rc=0
  GATE1_RECEIPT_CHECK_STATE=checker_refused
  _g1x_no() { GATE1_RECEIPT_CHECK_REASON="Gate 1: the receipt for PR #$pr comes from somewhere else, and $1"; return 1; }
  source="$(_g1x_receipt "$json" "$pr" "$repo" "$head" "$body")" || { _g1x_no "${source:-it cannot be read}"; return 1; }
  [[ -f "$checker" ]] || { _g1x_no "the project's checker ($name) is not there"; return 1; }
  [[ -n "$path" && -f "$path" ]] || { _g1x_no "there is no receipt file to show the checker"; return 1; }
  ph_unlike_main "$root" "$name"
  pull="$(gh pr view "$pr" --repo "$repo" --json state,headRefOid,baseRefName \
    --jq '"\(.state) \(.headRefOid) \(.baseRefName)"' 2>/dev/null)" || { _g1x_no "the pull request cannot be read"; return 1; }
  local state now branch
  read -r state now branch <<<"$pull"
  [[ "$state" == OPEN && "$now" == "$head" && -n "$branch" ]] \
    || { _g1x_no "the pull request is not open at ${head:0:12}"; return 1; }
  local coded
  coded="$(python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1]))' "$branch")" || coded=""
  base="$(gh api "repos/$repo/commits/heads/$coded" --jq .sha 2>/dev/null)" || base=""
  [[ "$base" =~ ^[0-9a-f]{40}$ ]] || { _g1x_no "the tip of its base branch cannot be read"; return 1; }
  out="$(mktemp)" || { _g1x_no "no temporary file"; return 1; }
  ph_run "$root" "$checker" "$repo" "$pr" "$head" "$base" "$path" >"$out" </dev/null || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    _g1x_no "the project's checker ($name) failed (exit $rc; 124 is the time limit)"
  elif ! _g1x_answer "$out" "$repo" "$pr" "$head" "$base" "$path" 2>/dev/null; then
    _g1x_no "the project's checker ($name) did not answer ok for this head, base and receipt"
  elif [[ "$(cat "$path")" != "$json" ]]; then
    _g1x_no "the receipt file changed while it was being checked"
  else
    rm -f "$out"
    GATE1_RECEIPT_CHECK_STATE=ok
    GATE1_RECEIPT_CHECK_REASON=authorized
    GATE1_RECEIPT_CHECK_VOUCHER="source $source, checker $name, head $head, base $base"
    echo "[gate1-receipt] PR #$pr: the receipt is vouched for by this project's own checker ($GATE1_RECEIPT_CHECK_VOUCHER)" >&2
    return 0
  fi
  rm -f "$out"
  return 1
}
