#!/usr/bin/env bash
# check-pr-dashboard-touched.sh <PR_NUMBER> [REPO]
#
# Exit 0 if the PR touches any file under dashboard/, 1 if it does not, 2 if the
# changed files cannot be read (callers must not take that for "no").
# Used by Team Lead and workflow_runner to gate browser-tester spawns.
#
# [REPO] is optional (D#2563): a PR number is not always on the code plane, so
# a caller that has already resolved which plane #PR lives on (see
# scripts/lib/pr-plane.sh) passes that slug explicitly. Omitted — the
# pre-D#2563 shape, still what loop-phased-step5.sh's _dashboard_touched
# wrapper calls — falls back to _resolve_code_repo exactly as before, so
# that caller (explicitly out of scope for D#2563) is unaffected.
#
# Usage:
#   bash scripts/check-pr-dashboard-touched.sh 123          && echo "dashboard touched"
#   bash scripts/check-pr-dashboard-touched.sh 123 owner/repo && echo "dashboard touched"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/repo-resolve.sh
source "$SCRIPT_DIR/lib/repo-resolve.sh"

PR="${1:?Usage: check-pr-dashboard-touched.sh <PR_NUMBER> [REPO]}"
_REPO="${2:-}"

# An unresolved plane must stop before `gh` runs: `gh pr diff --repo ""` exits 0
# against whatever the checkout's origin remote points at, so it would answer
# this predicate from the wrong repo instead of failing. It exits 0 ("assume
# dashboard touched") rather than 1, because every caller collapses non-zero to "no" and
# would otherwise silently skip the browser test.
if [ -z "$_REPO" ]; then
  _REPO="$(_resolve_code_repo 2>/dev/null || true)"
fi
if [ -z "${_REPO}" ]; then
  echo "[check-pr-dashboard-touched] ERROR: could not resolve a repo for PR #${PR} — reporting \"dashboard touched\" so the browser test is not silently skipped. Add a \"code_repo\" (or \"repo\") field to .autonomous-team/config.json, or set AUTONOMOUS_TEAM_REPO, or pass the resolved plane's repo explicitly." >&2
  exit 0
fi

# Read the whole list first: a failed read must not answer "not touched", and
# with pipefail a `grep -q` that stops early can fail the pipeline too.
if _FILES="$(gh pr diff --name-only "$PR" --repo "$_REPO")"; then
  grep -q '^dashboard/' <<<"$_FILES" && exit 0 || exit 1
fi

# GitHub refuses that diff above 300 files. The file list goes to 3000, and
# carries the old name of a rename. One line per page: files, dashboard ones.
_unread() {
  echo "[check-pr-dashboard-touched] ERROR: could not read the changed files of PR #${PR}." >&2
  exit 2
}
_PAGES="$(gh api "repos/${_REPO}/pulls/${PR}/files?per_page=100" --paginate \
  --jq '"\(length) \([.[] | select((.filename | startswith("dashboard/")) or ((.previous_filename // "") | startswith("dashboard/")))] | length)"')" || _unread
_TOTAL=0 _HITS=0
while read -r _n _h; do
  [[ "$_n" =~ ^[0-9]+$ && "$_h" =~ ^[0-9]+$ ]] || _unread
  _TOTAL=$((_TOTAL + _n)) _HITS=$((_HITS + _h))
done <<<"$_PAGES"
[ "$_HITS" -eq 0 ] || exit 0
[ "$_TOTAL" -lt 3000 ] && exit 1
echo "[check-pr-dashboard-touched] PR #${PR} lists ${_TOTAL} files, GitHub's limit, so the list may be incomplete: it is treated as touching dashboard/. The browser-test-passed label settles it." >&2
exit 0
