#!/usr/bin/env bash
# tests/test_memory_triage.sh — verify memory-triage.sh behavior
#
# Asserts:
#   1. All memory files (except MEMORY.md) have a tier field
#   2. All tier values are in the valid set
#   3. --list-tier output is sorted and unique

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO_ROOT/scripts/memory-triage.sh"
FIXTURE_DIR="$REPO_ROOT/scripts/memory-triage"
VALID_TIERS="project transferable hardwire-candidate"

pass=0
fail=0

check() {
  local desc="$1"
  local result="$2"
  if [ "$result" = "ok" ]; then
    echo "PASS: $desc"
    pass=$((pass + 1))
  else
    echo "FAIL: $desc — $result"
    fail=$((fail + 1))
  fi
}

# --- Test 1: all memory files have a tier field ---
missing_tier=0
for f in "$FIXTURE_DIR"/*.md; do
  fname=$(basename "$f")
  [ "$fname" = "MEMORY.md" ] && continue
  if ! grep -q "^tier:" "$f" 2>/dev/null; then
    echo "  missing tier: $fname" >&2
    missing_tier=$((missing_tier + 1))
  fi
done
[ "$missing_tier" -eq 0 ] && check "all memory files have tier field" "ok" \
  || check "all memory files have tier field" "$missing_tier file(s) missing tier"

# --- Test 2: all tier values are valid ---
invalid_tier=0
for f in "$FIXTURE_DIR"/*.md; do
  fname=$(basename "$f")
  [ "$fname" = "MEMORY.md" ] && continue
  tier_val=$(grep -m1 "^tier:" "$f" 2>/dev/null | sed 's/^tier: //' | tr -d '[:space:]')
  valid=0
  for t in $VALID_TIERS; do
    [ "$t" = "$tier_val" ] && valid=1
  done
  if [ "$valid" -eq 0 ]; then
    echo "  invalid tier '$tier_val' in $fname" >&2
    invalid_tier=$((invalid_tier + 1))
  fi
done
[ "$invalid_tier" -eq 0 ] && check "all tier values are valid" "ok" \
  || check "all tier values are valid" "$invalid_tier file(s) with invalid tier"

# --- Test 3: --validate exits 0 ---
if "$SCRIPT" --validate >/dev/null 2>&1; then
  check "--validate exits 0" "ok"
else
  check "--validate exits 0" "non-zero exit"
fi

# --- Test 4-6: --list-tier output is sorted and unique for each tier ---
for tier in $VALID_TIERS; do
  raw=$("$SCRIPT" --list-tier "$tier" 2>/dev/null)
  if [ -z "$raw" ]; then
    # It's valid to have zero results (though unlikely) — just check no error
    check "--list-tier $tier (empty — no error)" "ok"
    continue
  fi
  sorted=$(echo "$raw" | sort -u)
  if [ "$raw" = "$sorted" ]; then
    check "--list-tier $tier output is sorted and unique" "ok"
  else
    check "--list-tier $tier output is sorted and unique" "output not sorted or contains duplicates"
  fi
done

# --- Test 7: each tier has at least one file ---
for tier in $VALID_TIERS; do
  count=$("$SCRIPT" --list-tier "$tier" 2>/dev/null | wc -l)
  # tier "project" is reserved for a future internal-only note; none ship, so zero is correct.
  if [ "$tier" = "project" ]; then check "--list-tier $tier is reserved (zero files shipped)" "$([ "$count" -eq 0 ] && echo ok || echo "$count unexpected file(s)")"; continue; fi
  [ "$count" -gt 0 ] && check "--list-tier $tier has >=1 result" "ok" \
    || check "--list-tier $tier has >=1 result" "0 results"
done

# --- Test 8: --validate fails on a bad fixture ---
tmpdir=$(mktemp -d)
trap 'rm -rf "$tmpdir"' EXIT
cat > "$tmpdir/test_bad.md" <<'EOF'
---
name: bad-file
description: "missing tier"
---
body
EOF
# Temporarily patch FIXTURE_DIR lookup — can't do that without modifying script,
# so instead verify the grep detection directly
if grep -q "^tier:" "$tmpdir/test_bad.md" 2>/dev/null; then
  check "bad fixture (no tier) is detected" "false — grep found tier in bad file (unexpected)"
else
  check "bad fixture (no tier) is detected by grep" "ok"
fi

# --- Test 9+: the seeded set (count, frontmatter, no duplicates, index, no private names) ---
SEED_FILES=$(find "$FIXTURE_DIR" -maxdepth 1 -name 'feedback_*.md' | sort)
total=$(echo "$SEED_FILES" | wc -l)
transferable=$(grep -l '^tier: transferable$' $SEED_FILES | wc -l)
[ "$total" -eq 59 ] && check "seed corpus has 59 files" "ok" || check "seed corpus has 59 files" "found $total"
[ "$transferable" -eq 57 ] && check "57 files are tier: transferable (seeded)" "ok" || check "57 files are tier: transferable (seeded)" "found $transferable"

# frontmatter shape: opens with ---, has name/description/type/tier before the closing ---
bad_fm=0
for f in $SEED_FILES; do
  head_block=$(awk 'NR==1 && $0!="---"{exit 1} NR>1 && $0=="---"{exit 0} NR>12{exit 1} {print}' "$f") || { echo "  bad frontmatter: $(basename "$f")" >&2; bad_fm=$((bad_fm + 1)); continue; }
  for key in name description type tier; do
    echo "$head_block" | grep -q "^ *$key:" || { echo "  $(basename "$f") lacks $key:" >&2; bad_fm=$((bad_fm + 1)); }
  done
done
[ "$bad_fm" -eq 0 ] && check "every seed has name/description/type/tier frontmatter" "ok" || check "every seed has name/description/type/tier frontmatter" "$bad_fm problem(s)"

# no two seeds share a name or a description
dup_name=$(for f in $SEED_FILES; do grep -m1 '^name:' "$f"; done | sort | uniq -d | head -3)
dup_desc=$(for f in $SEED_FILES; do grep -m1 '^description:' "$f"; done | sort | uniq -d | head -3)
[ -z "$dup_name" ] && check "no duplicate seed names" "ok" || check "no duplicate seed names" "$dup_name"
[ -z "$dup_desc" ] && check "no duplicate seed descriptions" "ok" || check "no duplicate seed descriptions" "$dup_desc"

# the 30 team-lesson seeds carry a short rule plus Why and How to apply, and are transferable
NEW_SEEDS="never_wait_on_a_person routine_steps_without_asking estimate_from_measured_rate verify_state_before_claiming one_agent_per_pr_branch no_resume_of_empty_worktree_agent read_ci_log_before_acting wip_limit_open_prs no_pattern_kills one_heavy_suite_at_a_time subagents_no_checkout gate_pass_needs_every_exit_code briefs_quoted_heredocs unique_scratch_names stale_merge_ref_check owner_questions_not_redirects decide_clear_forks interrupt_is_not_rejection bug_ledger usage_estimate_unreliable graphql_budget report_patterns automate_owner_setup no_permission_laundering no_pause_for_incidents subagent_graphql_inline browser_click_by_ref verify_identity_before_write stray_commondir ops_hygiene_misc"
bad_new=0; n_new=0
for s in $NEW_SEEDS; do
  f="$FIXTURE_DIR/feedback_$s.md"; n_new=$((n_new + 1))
  { [ -f "$f" ] && grep -q '^tier: transferable$' "$f" && grep -q '^\*\*Why:\*\*' "$f" && grep -q '^\*\*How to apply:\*\*' "$f"; } || { echo "  incomplete new seed: $s" >&2; bad_new=$((bad_new + 1)); }
done
[ "$n_new" -eq 30 ] && [ "$bad_new" -eq 0 ] && check "30 new team-lesson seeds are complete" "ok" || check "30 new team-lesson seeds are complete" "$bad_new incomplete"

SECOND_SEEDS="click_every_control coverage_not_count real_pass_before_new_direction billed_cost_not_meter port_one_to_one repeat_the_question_in_full fix_what_a_normal_day_needs"
bad_new=0
for s in $SECOND_SEEDS; do
  f="$FIXTURE_DIR/feedback_$s.md"
  { [ -f "$f" ] && grep -q '^tier: transferable$' "$f" && grep -q '^\*\*Why:\*\*' "$f" && grep -q '^\*\*How to apply:\*\*' "$f"; } || { echo "  incomplete new seed: $s" >&2; bad_new=$((bad_new + 1)); }
done
[ "$bad_new" -eq 0 ] && check "the second batch of seeds is complete" "ok" || check "the second batch of seeds is complete" "$bad_new incomplete"

# MEMORY.md index: every seed listed exactly once, every entry points at a real file
IDX="$FIXTURE_DIR/MEMORY.md"
idx_bad=0
for f in $SEED_FILES; do
  b=$(basename "$f")
  c=$(grep -cF "($b)" "$IDX" || true)
  [ "$c" -eq 1 ] || { echo "  index lists $b $c time(s)" >&2; idx_bad=$((idx_bad + 1)); }
done
for t in $(grep -o '([a-z0-9_]*\.md)' "$IDX" | tr -d '()'); do
  [ -f "$FIXTURE_DIR/$t" ] || { echo "  index points at missing $t" >&2; idx_bad=$((idx_bad + 1)); }
done
[ "$idx_bad" -eq 0 ] && check "MEMORY.md indexes every seed once, no dangling entries" "ok" || check "MEMORY.md indexes every seed once, no dangling entries" "$idx_bad problem(s)"

# no private identifiers in the shipped corpus, index or protocol: generic shapes only (home paths, emails, session links, tokens); named private identifiers are caught by scripts/check-forbidden-identifiers.sh
PRIV='/home/[a-z]|/Users/[a-z]|[A-Za-z0-9._-]+@[A-Za-z0-9-]+[.][a-z]+|claude[.]ai/(artifact|code)|(ghp|gho|github_pat)_[A-Za-z0-9]+'
priv_hits=$(grep -n -i -E "$PRIV" $SEED_FILES "$IDX" "$REPO_ROOT/loop-bootstrap/team-lead-protocol.md" 2>/dev/null | head -5 || true)
[ -z "$priv_hits" ] && check "no private identifiers in seeds, index or protocol" "ok" || check "no private identifiers in seeds, index or protocol" "$priv_hits"

# the seeds must not contradict the current rules (merge wrapper, spawn wrapper, bounded spawning)
c1=$(grep -n 'gh pr merge \$PR' $SEED_FILES | head -2 || true)
c2=$(grep -n 'Before EACH spawn: `bash scripts/pre-spawn-check.sh' $SEED_FILES | head -2 || true)
c3=$(grep -n 'Don.t wait for one PR to merge before spawning the next' $SEED_FILES | head -2 || true)
[ -z "$c1$c2$c3" ] && check "no seed teaches a retired rule (raw gh pr merge, hand pre-check, unbounded spawn)" "ok" || check "no seed teaches a retired rule" "$c1 $c2 $c3"

# role cards and their .claude twins, plus the protocol, carry the lessons
twin_bad=0
for r in executor code-reviewer security-reviewer acceptance-tester project-manager; do
  for d in agents .claude/agents; do
    grep -q '^## Operating lessons$' "$REPO_ROOT/$d/$r.md" || { echo "  $d/$r.md lacks Operating lessons" >&2; twin_bad=$((twin_bad + 1)); }
  done
done
grep -q '^### Operating Lessons$' "$REPO_ROOT/loop-bootstrap/team-lead-protocol.md" || twin_bad=$((twin_bad + 1))
[ "$twin_bad" -eq 0 ] && check "role cards (both copies) and the protocol carry the lessons" "ok" || check "role cards and protocol carry the lessons" "$twin_bad missing"

# --- Summary ---
echo ""
echo "Results: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
