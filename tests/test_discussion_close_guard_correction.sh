#!/usr/bin/env bash
# tests/test_discussion_close_guard_correction.sh - the correction override.
#
# Proves the new optional 5th argument to
# scripts/lib/discussion-close-guard.sh's discussion_close_decision(): a
# trusted `## Correction C<n>` comment's already-extracted override (the
# integer scripts/lib/planned_prs_correction.py produces) replaces the
# body/comment maximum outright, in either direction, while every existing
# call shape (1-4 arguments; no correction present) keeps behaving exactly
# as before.
#
# Run under `set -euo pipefail`, same discipline scripts/post-merge-hook.sh
# and merge-and-hook.sh use — this test's own assertions never rely on an
# unguarded failing command, so sourcing and calling the guard here proves
# nothing about it breaks under that mode either.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# shellcheck source=scripts/lib/discussion-close-guard.sh
source "$REPO_ROOT/scripts/lib/discussion-close-guard.sh"

PASS=0
FAIL=0

_assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $label"
    echo "      expected: '$expected'"
    echo "      actual:   '$actual'"
  fi
}

_assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $label"
    echo "      expected to contain: '$needle'"
    echo "      actual: '$haystack'"
  fi
}

# ── (a) body declares 2, override 3, merged 2 -> hold ───────────────────────
discussion_close_decision "planned_prs: 2" "2" "false" "" "3"
_assert_eq "(a) body 2, override 3, merged 2 -> hold" "hold" "$CLOSE_DECISION"
_assert_eq "(a) PLANNED_PRS reflects the override" "3" "$PLANNED_PRS"
_assert_eq "(a) PLANNED_PRS_SOURCE is correction" "correction" "$PLANNED_PRS_SOURCE"

# ── (b) body declares 6, override 7, merged 6 -> hold; merged 7 -> close ────
discussion_close_decision "planned_prs: 6" "6" "false" "" "7"
_assert_eq "(b) body 6, override 7, merged 6 -> hold" "hold" "$CLOSE_DECISION"

discussion_close_decision "planned_prs: 6" "7" "false" "" "7"
_assert_eq "(b) body 6, override 7, merged 7 -> close" "close" "$CLOSE_DECISION"

# ── (c) body declares 5, override 3, merged 3 -> close, source: correction ──
# The count going DOWN — the one thing the old maximum rule could never do.
discussion_close_decision "planned_prs: 5" "3" "false" "" "3"
_assert_eq "(c) body 5, override 3, merged 3 -> close" "close" "$CLOSE_DECISION"
_assert_contains "(c) CLOSE_REASON names the correction source" "source: correction" "$CLOSE_REASON"

# ── (d) override 0, merged 9 -> hold (deliberate hold-open, D#2272) ─────────
discussion_close_decision "planned_prs: 5" "9" "false" "" "0"
_assert_eq "(d) override 0, merged 9 -> hold" "hold" "$CLOSE_DECISION"
_assert_eq "(d) PLANNED_PRS is 0" "0" "$PLANNED_PRS"

# ── (e) override empty: matches today's earlier behaviour exactly ─────────

# body 2 plus comment 5 -> resolves 5, source: comment (maximum rule)
discussion_close_decision "planned_prs: 2" "5" "false" "planned_prs: 5" ""
_assert_eq "(e) body 2 + comment 5, no override -> resolves 5" "5" "$PLANNED_PRS"
_assert_eq "(e) body 2 + comment 5, no override -> source comment" "comment" "$PLANNED_PRS_SOURCE"
_assert_eq "(e) body 2 + comment 5, merged 5 -> close" "close" "$CLOSE_DECISION"

# body 1 -> close
discussion_close_decision "planned_prs: 1" "0" "false" "" ""
_assert_eq "(e) body 1, no override -> close" "close" "$CLOSE_DECISION"

# body 0 -> hold
discussion_close_decision "planned_prs: 0" "9" "false" "" ""
_assert_eq "(e) body 0, no override -> hold" "hold" "$CLOSE_DECISION"

# no field -> unknown
discussion_close_decision "just some prose, no field at all" "0" "false" "" ""
_assert_eq "(e) no field, no override -> unknown" "unknown" "$CLOSE_DECISION"

# no field plus umbrella -> hold
discussion_close_decision "just some prose, no field at all" "0" "true" "" ""
_assert_eq "(e) no field + umbrella, no override -> hold" "hold" "$CLOSE_DECISION"

# ── (f) a non-integer override is ignored, falls back to the maximum rule ───
for BAD_OVERRIDE in "abc" "-1" "3x"; do
  discussion_close_decision "planned_prs: 2" "2" "false" "" "$BAD_OVERRIDE"
  _assert_eq "(f) non-integer override '$BAD_OVERRIDE' ignored -> PLANNED_PRS falls back to body" "2" "$PLANNED_PRS"
  _assert_eq "(f) non-integer override '$BAD_OVERRIDE' ignored -> source body" "body" "$PLANNED_PRS_SOURCE"
  _assert_eq "(f) non-integer override '$BAD_OVERRIDE' ignored -> close (2 declared, 2 merged)" "close" "$CLOSE_DECISION"
done

# ── (g) CWE-190: an out-of-range override wraps in bash's signed 64-bit
#    -eq/-ge arithmetic unless it's capped before it ever gets there
#    Both exact values from the security finding.
discussion_close_decision "planned_prs: 5" "0" "false" "" "18446744073709551617"
_assert_eq "(g) huge override (wraps to 1) ignored -> PLANNED_PRS falls back to body" "5" "$PLANNED_PRS"
_assert_eq "(g) huge override ignored -> source body" "body" "$PLANNED_PRS_SOURCE"
_assert_eq "(g) huge override ignored -> hold (0 of 5 merged)" "hold" "$CLOSE_DECISION"

discussion_close_decision "planned_prs: 5" "0" "false" "" "9223372036854775808"
_assert_eq "(g) negative-wrap override (2^63) ignored -> PLANNED_PRS falls back to body" "5" "$PLANNED_PRS"
_assert_eq "(g) negative-wrap override ignored -> hold (0 of 5 merged)" "hold" "$CLOSE_DECISION"

# Boundary: exactly 4 digits is honored; 5 digits is rejected.
discussion_close_decision "planned_prs: 2" "0" "false" "" "9999"
_assert_eq "(g) 4-digit override (9999) honored -> PLANNED_PRS is 9999" "9999" "$PLANNED_PRS"

discussion_close_decision "planned_prs: 2" "2" "false" "" "10000"
_assert_eq "(g) 5-digit override (10000) rejected -> PLANNED_PRS falls back to body" "2" "$PLANNED_PRS"
_assert_eq "(g) 5-digit override rejected -> close (2 declared, 2 merged)" "close" "$CLOSE_DECISION"

# ── (h) the same wrap exists in the pre-existing body/comment maximum-rule
#    path (no override involved at all) — fixed alongside it for the same
#    reason, per the security finding's "Informational" note.
discussion_close_decision "planned_prs: 18446744073709551617" "0" "false" "" ""
_assert_eq "(h) huge body value excluded -> no valid anchored value at all -> unknown" "unknown" "$CLOSE_DECISION"

discussion_close_decision "planned_prs: 9223372036854775808" "0" "false" "" ""
_assert_eq "(h) negative-wrap body value excluded -> unknown" "unknown" "$CLOSE_DECISION"

discussion_close_decision "$(printf 'planned_prs: 3\nplanned_prs: 18446744073709551617')" "3" "false" "" ""
_assert_eq "(h) huge value excluded, valid 3 elsewhere still resolves" "3" "$PLANNED_PRS"
_assert_eq "(h) huge value excluded, valid 3 -> close (3 declared, 3 merged)" "close" "$CLOSE_DECISION"

# ── (i) SHOULD FIX: the planned_prs==1 close reason names its real source,
#    not a hard-coded "Spec frontmatter" that's wrong whenever the value
#    came from a correction override instead.
discussion_close_decision "planned_prs: 4" "0" "false" "" "1"
_assert_contains "(i) override-sourced planned_prs:1 close reason names the correction" "source: correction" "$CLOSE_REASON"
_assert_eq "(i) override-sourced planned_prs:1 close reason doesn't say 'Spec frontmatter'" "planned_prs: 1 declared (source: correction) — single-PR Discussion, closing." "$CLOSE_REASON"

# ── Summary ───────────────────────────────────────────────────────────────
echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
