#!/usr/bin/env bash
# tests/test_loop_bootstrap.sh — integration test for loop-bootstrap/bootstrap.sh
#
# Creates a fresh git-init'd repo in /tmp, runs bootstrap, asserts expected files
# are present, then re-runs to verify idempotency.

set -euo pipefail
# These suites pin the legacy (layout 1) install; layout 2 is covered by test_bootstrap_layout2.sh.
export LOOP_BOOTSTRAP_LAYOUT=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$REPO_ROOT/loop-bootstrap/bootstrap.sh"

# All scratch paths for this suite live under one mktemp'd directory so
# concurrent runs of this suite (e.g. two reviewers in separate worktrees)
# never race on a shared fixed /tmp path (D#2254).
RUN_TMP="$(mktemp -d /tmp/test_loop_bootstrap.XXXXXX)"
trap 'rm -rf "$RUN_TMP"; rm -f "$REPO_ROOT"/loop-bootstrap/.bootstrap-st-copy.*.sh' EXIT

TARGET="$RUN_TMP/test-cold-start"
# Seeded memories land in the user's Claude config dir, never in the repo; keep
# this suite out of the real one.
export CLAUDE_CONFIG_DIR="$RUN_TMP/claude-config"

PASS=0
FAIL=0

# Originals are saved per run under adopted-originals/<run>/<rel>; print the newest.
bkp() { local f; for f in "$1"/.autonomous-team/adopted-originals/*/"$2"; do :; done; echo "$f"; }

pass() { echo "  PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }

assert_file() {
  local path="$1"
  if [[ -f "$path" ]]; then
    pass "file exists: $path"
  else
    fail "missing file: $path"
  fi
}

assert_dir() {
  local path="$1"
  if [[ -d "$path" ]]; then
    pass "dir exists: $path"
  else
    fail "missing dir: $path"
  fi
}

# Shared with rewrite_tree_identifiers (loop-bootstrap/bootstrap.sh) and the
# drift check in tests/test_loop_bootstrap_extended.sh: one allowlist file,
# read the same way by all three consumers, so none of them can carry its
# own, disagreeing copy of "which paths are allowed to keep naming the
# engine's own identity" (D#2614). A path on this list is a documented,
# deliberate survivor — scripts/engine-sync/ and scripts/update-check.sh —
# not a leak the two checks below should be flagging.
ENGINE_IDENTITY_ALLOWLIST_FILE="$REPO_ROOT/loop-bootstrap/engine-identity-allowlist.txt"
ENGINE_IDENTITY_ALLOWLIST=()
if [[ -s "$ENGINE_IDENTITY_ALLOWLIST_FILE" ]]; then
  while IFS= read -r _eial_line; do
    [[ -z "$_eial_line" || "$_eial_line" == \#* ]] && continue
    ENGINE_IDENTITY_ALLOWLIST+=("$_eial_line")
  done < "$ENGINE_IDENTITY_ALLOWLIST_FILE"
fi

# _engine_identity_allowlisted <target-relative-path>
_engine_identity_allowlisted() {
  local rel="$1" entry
  for entry in "${ENGINE_IDENTITY_ALLOWLIST[@]}"; do
    if [[ "$entry" == */ ]]; then
      [[ "$rel" == "$entry"* ]] && return 0
    else
      [[ "$rel" == $entry ]] && return 0
    fi
  done
  return 1
}

echo ""
echo "--- memory_is_tier_transferable: matches only inside frontmatter (D#2598 fix-round item 3) ---"
# A bare `grep -q '^tier: transferable$' "$f"` matches that string ANYWHERE
# in the file, including a memory's own BODY prose — e.g. a note that
# happens to quote or discuss another file's tier value. Extract the real
# function from bootstrap.sh (not a hand-duplicated copy, so this test
# cannot silently drift from the implementation) and prove it looks only at
# the frontmatter block.
MEMTIER_FN_SRC=$(sed -n '/^memory_is_tier_transferable() {/,/^}/p' "$BOOTSTRAP")
if [[ -z "$MEMTIER_FN_SRC" ]]; then
  fail "could not extract memory_is_tier_transferable() from $BOOTSTRAP — has it been renamed?"
else
  eval "$MEMTIER_FN_SRC"

  MEMTIER_TMP="$RUN_TMP/memtier-fixtures"
  mkdir -p "$MEMTIER_TMP"

  # Fixture A: tier:hardwire-candidate in frontmatter, but the BODY prose
  # happens to contain the literal line "tier: transferable" (quoting or
  # discussing some other file). Must NOT be treated as transferable.
  cat > "$MEMTIER_TMP/fixture-body-mention.md" <<'EOF'
---
name: fixture-body-mention
tier: hardwire-candidate
---
This note is not itself transferable. For contrast, another memory in this
corpus carries this exact line in ITS frontmatter:
tier: transferable
That line above is body prose, not frontmatter, and must not count.
EOF
  if memory_is_tier_transferable "$MEMTIER_TMP/fixture-body-mention.md"; then
    fail "body-only 'tier: transferable' mention was wrongly treated as frontmatter tier:transferable"
  else
    pass "body-only 'tier: transferable' mention correctly NOT treated as tier:transferable"
  fi

  # Fixture B: tier:transferable genuinely in frontmatter. Must be detected.
  cat > "$MEMTIER_TMP/fixture-real-transferable.md" <<'EOF'
---
name: fixture-real-transferable
tier: transferable
---
Body text, irrelevant to tier detection.
EOF
  if memory_is_tier_transferable "$MEMTIER_TMP/fixture-real-transferable.md"; then
    pass "genuine frontmatter tier:transferable correctly detected"
  else
    fail "genuine frontmatter tier:transferable was NOT detected"
  fi
fi

echo ""
echo "--- scripts/memory-triage/: no tier:transferable file carries a session identifier (D#2598 fix-round 2 item 1) ---"
# Direct source-corpus scan, independent of running a full bootstrap: every
# tier:transferable file must be free of (1) an originSessionId frontmatter
# field and (2) a bare UUID-shaped string anywhere in the file
# ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}, case
# insensitive) -- catches a session ID narrated in prose even without the
# originSessionId key naming it. Non-transferable (tier:hardwire-candidate)
# files are deliberately NOT checked here -- they never ship, and scrubbing
# them isn't required by their lesson.
TRIAGE_SESSION_LEAKS=""
if [[ -d "$REPO_ROOT/scripts/memory-triage" ]]; then
  while IFS= read -r -d '' tf; do
    [[ "$(basename "$tf")" == "MEMORY.md" ]] && continue
    memory_is_tier_transferable "$tf" || continue
    if grep -qiE '^[[:space:]]*originSessionId:|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$tf" 2>/dev/null; then
      TRIAGE_SESSION_LEAKS="${TRIAGE_SESSION_LEAKS}$(basename "$tf")"$'\n'
    fi
  done < <(find "$REPO_ROOT/scripts/memory-triage" -maxdepth 1 -type f -name '*.md' -print0 2>/dev/null)
fi
if [[ -z "$TRIAGE_SESSION_LEAKS" ]]; then
  pass "no tier:transferable file in scripts/memory-triage/ carries a session identifier"
else
  fail "tier:transferable file(s) in scripts/memory-triage/ still carry a session identifier:"
  echo "$TRIAGE_SESSION_LEAKS"
fi

echo ""
echo "--- scripts/memory-triage/: no file carries an originSessionId frontmatter field ---"
# Tier-independent: the originSessionId frontmatter key names this repo's own
# session, which must never ship or linger anywhere in the corpus — not even
# in tier:hardwire-candidate files that are excluded from installs. Lesson
# prose is untouched by this check; only the frontmatter key is asserted
# absent (case-insensitive, leading whitespace tolerated).
TRIAGE_ORIGIN_KEYS=""
if [[ -d "$REPO_ROOT/scripts/memory-triage" ]]; then
  while IFS= read -r -d '' mf; do
    if grep -qiE '^[[:space:]]*originSessionId:' "$mf" 2>/dev/null; then
      TRIAGE_ORIGIN_KEYS="${TRIAGE_ORIGIN_KEYS}$(basename "$mf")"$'\n'
    fi
  done < <(find "$REPO_ROOT/scripts/memory-triage" -maxdepth 1 -type f -name '*.md' -print0 2>/dev/null)
fi
if [[ -z "$TRIAGE_ORIGIN_KEYS" ]]; then
  pass "no file in scripts/memory-triage/ carries an originSessionId frontmatter field"
else
  fail "file(s) in scripts/memory-triage/ still carry an originSessionId frontmatter field:"
  echo "$TRIAGE_ORIGIN_KEYS"
fi

echo ""
echo "=== test_loop_bootstrap ==="
echo ""

# Setup: fresh git-init'd target
rm -rf "$TARGET"
mkdir -p "$TARGET"
git -C "$TARGET" init -q
echo "Created fresh git repo at $TARGET"

# --- Run bootstrap ---
echo ""
echo "--- Running bootstrap.sh ---"
bash "$BOOTSTRAP" --repo acme/test-cold-start "$TARGET"

# Derive slug the same way bootstrap.sh does
TARGET_REAL="$(realpath "$TARGET")"
TARGET_SLUG=$(printf '%s' "$TARGET_REAL" | sed 's/[^A-Za-z0-9]/-/g')
MEMORY_DEST="$CLAUDE_CONFIG_DIR/projects/${TARGET_SLUG}/memory"

echo ""
echo "--- Asserting memories ---"
assert_dir "$MEMORY_DEST"
# At least one transferable memory file must be present
MEMORY_COUNT=$(ls "$MEMORY_DEST"/*.md 2>/dev/null | wc -l || echo 0)
if [[ "$MEMORY_COUNT" -gt 0 ]]; then
  pass "memory files installed ($MEMORY_COUNT files)"
else
  fail "no memory files found in $MEMORY_DEST"
fi

# D#2598 item 13/14: memories are derived from scripts/memory-triage/ by
# tier, not hand-copied from loop-bootstrap/memories/ (that directory no
# longer exists). A tier:transferable file must be installed; a
# tier:hardwire-candidate file must NOT be.
if [[ -f "$MEMORY_DEST/feedback_no_nested_coordinator.md" ]]; then
  pass "tier:transferable memory installed (feedback_no_nested_coordinator.md)"
else
  fail "tier:transferable memory missing: feedback_no_nested_coordinator.md"
fi
if [[ -f "$MEMORY_DEST/feedback_no_runaway_loops.md" ]]; then
  fail "tier:hardwire-candidate memory was installed (should be excluded): feedback_no_runaway_loops.md"
else
  pass "tier:hardwire-candidate memory correctly excluded (feedback_no_runaway_loops.md)"
fi
if [[ -f "$MEMORY_DEST/MEMORY.md" ]] && ! diff -q "$MEMORY_DEST/MEMORY.md" "$REPO_ROOT/scripts/memory-triage/MEMORY.md" >/dev/null; then
  pass "memory index is the generated one, not the corpus MEMORY.md"
else
  fail "memory index missing or is the corpus MEMORY.md (corpus tooling, not adopter guidance)"
fi
if [[ -d "$TARGET/.claude/projects" ]]; then
  fail "bootstrap wrote .claude/projects inside the repo"
else
  pass "nothing written under .claude/projects in the repo"
fi

# D#2598 fix-round 2 item 1: no memory bootstrap installs (i.e. every
# tier:transferable file) may carry an internal Claude session identifier.
# Two patterns, checked over every installed memory file:
#   1. An `originSessionId:` frontmatter field (any value) — this repo's own
#      session-tracking metadata, meaningless and identifying to an adopter.
#   2. A bare UUID-shaped string anywhere in the file
#      ([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}, case
#      insensitive) — catches a session ID narrated in prose/a URL even
#      without the originSessionId frontmatter key naming it.
SESSION_LEAK_FILES=""
while IFS= read -r -d '' mf; do
  if grep -qiE '^[[:space:]]*originSessionId:|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$mf" 2>/dev/null; then
    SESSION_LEAK_FILES="${SESSION_LEAK_FILES}${mf#"$MEMORY_DEST"/}"$'\n'
  fi
done < <(find "$MEMORY_DEST" -maxdepth 1 -type f -name '*.md' -print0 2>/dev/null)
if [[ -z "$SESSION_LEAK_FILES" ]]; then
  pass "no installed memory carries an originSessionId field or a UUID-shaped session reference"
else
  fail "installed memory file(s) still carry a session identifier:"
  echo "$SESSION_LEAK_FILES"
fi

echo ""
echo "--- Asserting scripts ---"
assert_dir "$TARGET/scripts"
assert_file "$TARGET/scripts/spawn-agent.sh"
assert_file "$TARGET/scripts/pre-spawn-check.sh"
assert_file "$TARGET/scripts/post-agent-hook.sh"
assert_file "$TARGET/scripts/subagent-stop-hook.sh"
assert_dir "$TARGET/scripts/lib"
assert_file "$TARGET/scripts/lib/working-principles.sh"
assert_file "$TARGET/scripts/lib/panel-helpers.sh"
assert_file "$TARGET/scripts/lib/gh-token.sh"

echo ""
echo "--- Asserting start-the-day.sh / merge-and-hook.sh ship byte-identical (D#2598) ---"
assert_file "$TARGET/scripts/start-the-day.sh"
if cmp -s "$REPO_ROOT/scripts/start-the-day.sh" "$TARGET/scripts/start-the-day.sh"; then
  pass "installed scripts/start-the-day.sh is byte-identical to the live copy"
else
  fail "installed scripts/start-the-day.sh differs from the live copy"
fi
# The installed copy must carry both the self-heal section and the step-1b
# working-tree-divergence / HEAD-restore section — the two pieces the old
# 301-line adopter variant lacked entirely.
if grep -q '^echo "## Self-heal checks"$' "$TARGET/scripts/start-the-day.sh"; then
  pass "installed start-the-day.sh contains the self-heal section header"
else
  fail "installed start-the-day.sh is missing the self-heal section header"
fi
if grep -q '^echo "## 1b. Working-tree divergence check"$' "$TARGET/scripts/start-the-day.sh"; then
  pass "installed start-the-day.sh contains the step-1b HEAD-restore/divergence section header"
else
  fail "installed start-the-day.sh is missing the step-1b HEAD-restore/divergence section header"
fi

assert_file "$TARGET/scripts/merge-and-hook.sh"
if cmp -s "$REPO_ROOT/scripts/merge-and-hook.sh" "$TARGET/scripts/merge-and-hook.sh"; then
  pass "installed scripts/merge-and-hook.sh is byte-identical to the live copy"
else
  fail "installed scripts/merge-and-hook.sh differs from the live copy"
fi

# start-dashboard.sh is the one remaining deliberate project-agnostic
# variant — it must come from loop-bootstrap/, NOT the live copy.
assert_file "$TARGET/scripts/start-dashboard.sh"
if cmp -s "$REPO_ROOT/loop-bootstrap/scripts/start-dashboard.sh" "$TARGET/scripts/start-dashboard.sh"; then
  pass "installed scripts/start-dashboard.sh matches the loop-bootstrap project-agnostic variant"
else
  fail "installed scripts/start-dashboard.sh does not match the loop-bootstrap variant"
fi

# The old hand-maintained loop-bootstrap/scripts/ copies of start-the-day.sh
# and merge-and-hook.sh are gone from this repo entirely (D#2598 items 1-2).
if [[ -e "$REPO_ROOT/loop-bootstrap/scripts/start-the-day.sh" ]]; then
  fail "loop-bootstrap/scripts/start-the-day.sh still exists — should have been removed"
else
  pass "loop-bootstrap/scripts/start-the-day.sh no longer exists"
fi
if [[ -e "$REPO_ROOT/loop-bootstrap/scripts/merge-and-hook.sh" ]]; then
  fail "loop-bootstrap/scripts/merge-and-hook.sh still exists — should have been removed"
else
  pass "loop-bootstrap/scripts/merge-and-hook.sh no longer exists"
fi
if [[ -e "$REPO_ROOT/loop-bootstrap/memories" ]]; then
  fail "loop-bootstrap/memories/ still exists — memories should be derived from scripts/memory-triage/ by tier"
else
  pass "loop-bootstrap/memories/ no longer exists"
fi

echo ""
echo "--- Asserting no project-identity leak after a foreign-slug bootstrap (D#2598 fix-round item 2) ---"
# A reviewer's real acme/widget install had 79 mentions of
# autonomous-agent-7/fulcrumaxe in .claude/agents/ alone, because only the
# pre-rename SOURCE_REPO literal was ever being rewritten. $TARGET was
# bootstrapped above with --repo acme/test-cold-start (this repo's own
# slug nowhere in that string), so any surviving mention of either this
# project's legacy or current Discussion-plane slug is a real leak.
LEGACY_LEAK_FILES=$(grep -rl "autonomous-agent-7" "$TARGET" 2>/dev/null || true)
# Documented exceptions (D#2598 fix-round item 2a). The two test files use
# this project's own slug purely as arbitrary/illustrative test data, never
# as a functional identity a script or role file reads at runtime (see the
# PR body for the full explanation of each). config.json's "bot_account" is
# NOT a hardcoded literal at all — bootstrap.sh's step 16b resolves it from
# whichever GitHub account `gh` is actually authenticated as in the CI
# runner or dev sandbox invoking this suite; in THIS repo's own CI/sandbox
# that legitimately IS this project's own bot account, which is correct
# behavior, not a leak (a real third-party adopter's runner would resolve
# to THEIR OWN authenticated account instead).
#
# scripts/ci/commands-twin-divergence-guard.sh's bare "autonomous-agent-7"
# occurrences (fix-round 2 item 2) are its OWN regression-scan pattern —
# `grep -q "autonomous-agent-7" "$top_path"` and the FAIL message that names
# it — a bare word, not a "autonomous-agent-7/fulcrumaxe" slug or a
# owner:"autonomous-agent-7" split form, so rewrite_tree_identifiers has
# nothing there to match and correctly leaves it alone: the guard's job is
# to detect this exact string, so it has to contain it. This is the
# detector, not a leak.
KNOWN_FIXTURE_EXCEPTIONS="fx_engine/tests/test_envelope_check.py
fx_engine/tests/test_trust_id_resolver.py
.autonomous-team/config.json
scripts/ci/commands-twin-divergence-guard.sh"
UNEXPECTED_LEAKS=""
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  rel="${f#"$TARGET"/}"
  if ! grep -qxF "$rel" <<<"$KNOWN_FIXTURE_EXCEPTIONS" && ! _engine_identity_allowlisted "$rel"; then
    UNEXPECTED_LEAKS="${UNEXPECTED_LEAKS}${rel}"$'\n'
  fi
done <<<"$LEGACY_LEAK_FILES"
if [[ -z "$UNEXPECTED_LEAKS" ]]; then
  pass "no unexpected 'autonomous-agent-7' mention anywhere in the installed tree"
else
  fail "unexpected 'autonomous-agent-7' mention(s) found:"
  echo "$UNEXPECTED_LEAKS"
fi

# fulcrumaxe/fulcrumaxe (the code-plane slug) has two roles: this project's
# own identity (must be rewritten) and the public engine repo an update
# check must always target (must NOT be rewritten). The only places it
# should survive are .autonomous-team/engine-install.json's source_repo
# (never passed to rewrite_tree_identifiers at all) and whatever the
# engine-identity allowlist names (checked via _engine_identity_allowlisted
# above, same file scripts/engine-sync/'s fetch.py and scripts/update-
# check.sh are on) — anywhere else is a project-identity leak.
CODEPLANE_LEAK_FILES=$(grep -rl "fulcrumaxe/fulcrumaxe" "$TARGET" 2>/dev/null || true)
UNEXPECTED_CODEPLANE_LEAKS=""
while IFS= read -r f; do
  [[ -z "$f" ]] && continue
  rel="${f#"$TARGET"/}"
  if [[ "$rel" != ".autonomous-team/engine-install.json" ]] && ! _engine_identity_allowlisted "$rel"; then
    UNEXPECTED_CODEPLANE_LEAKS="${UNEXPECTED_CODEPLANE_LEAKS}${rel}"$'\n'
  fi
done <<<"$CODEPLANE_LEAK_FILES"
if [[ -z "$UNEXPECTED_CODEPLANE_LEAKS" ]]; then
  pass "no project-identity use of 'fulcrumaxe/fulcrumaxe' outside the documented engine-update reference"
else
  fail "unexpected project-identity 'fulcrumaxe/fulcrumaxe' mention(s) found:"
  echo "$UNEXPECTED_CODEPLANE_LEAKS"
fi

# The engine-update references must still name the real engine repo after
# rewriting, not the adopter's own --repo.
if grep -q '"source_repo": "fulcrumaxe/fulcrumaxe"' "$TARGET/.autonomous-team/engine-install.json" 2>/dev/null; then
  pass "engine-install.json source_repo still names fulcrumaxe/fulcrumaxe after a foreign-slug bootstrap"
else
  fail "engine-install.json source_repo does not name fulcrumaxe/fulcrumaxe (got: $(cat "$TARGET/.autonomous-team/engine-install.json" 2>/dev/null))"
fi
if grep -q '_ENGINE_UPSTREAM_OWNER="fulcrumaxe"' "$TARGET/scripts/update-check.sh" 2>/dev/null \
   && grep -q '_ENGINE_UPSTREAM_NAME="fulcrumaxe"' "$TARGET/scripts/update-check.sh" 2>/dev/null; then
  pass "installed scripts/update-check.sh still targets fulcrumaxe/fulcrumaxe for engine updates after a foreign-slug bootstrap"
else
  fail "installed scripts/update-check.sh's engine-repo constant was rewritten away from fulcrumaxe/fulcrumaxe"
fi

echo ""
echo "--- Asserting agents ---"
assert_dir "$TARGET/.claude/agents"
AGENT_COUNT=$(ls "$TARGET/.claude/agents"/*.md 2>/dev/null | wc -l || echo 0)
if [[ "$AGENT_COUNT" -gt 0 ]]; then
  pass "agent role files installed ($AGENT_COUNT files)"
else
  fail "no agent files found in $TARGET/.claude/agents"
fi
assert_file "$TARGET/.claude/agents/executor.md"
assert_file "$TARGET/.claude/agents/code-reviewer.md"
assert_file "$TARGET/.claude/agents/project-manager.md"

echo ""
echo "--- Asserting templates ---"
assert_dir "$TARGET/fx_engine/spawn_templates"
TMPL_COUNT=$(ls "$TARGET/fx_engine/spawn_templates"/*.tmpl 2>/dev/null | wc -l || echo 0)
if [[ "$TMPL_COUNT" -gt 0 ]]; then
  pass "spawn templates installed ($TMPL_COUNT files)"
else
  fail "no templates found in $TARGET/fx_engine/spawn_templates"
fi

echo ""
echo "--- Asserting CLAUDE.md ---"
assert_file "$TARGET/CLAUDE.md"

# --- Idempotency test ---
echo ""
echo "--- Idempotency: re-running bootstrap ---"

# .autonomous-team/engine-install.json (D#2335 PR 1) is deliberately excluded
# from this whole-tree comparison: it carries a wall-clock bootstrapped_at
# field that legitimately changes on every invocation by design (bootstrap.sh
# step 19a runs unconditionally). tests/test_loop_bootstrap_extended.sh
# excludes the same path for the same reason.
ENGINE_INSTALL_STAMP="$TARGET/.autonomous-team/engine-install.json"

# Snapshot checksums before
BEFORE=$(find "$TARGET" -type f -not -path "$ENGINE_INSTALL_STAMP" | sort | xargs md5sum 2>/dev/null || find "$TARGET" -type f -not -path "$ENGINE_INSTALL_STAMP" | sort | xargs sha256sum)

bash "$BOOTSTRAP" --repo acme/test-cold-start --force "$TARGET" > $RUN_TMP/bootstrap-rerun.log 2>&1

# Snapshot checksums after
AFTER=$(find "$TARGET" -type f -not -path "$ENGINE_INSTALL_STAMP" | sort | xargs md5sum 2>/dev/null || find "$TARGET" -type f -not -path "$ENGINE_INSTALL_STAMP" | sort | xargs sha256sum)

if [[ "$BEFORE" == "$AFTER" ]]; then
  pass "idempotent: re-run produced no diff (excluding the engine-install.json timestamp)"
else
  fail "not idempotent: re-run changed files"
  diff <(echo "$BEFORE") <(echo "$AFTER") | head -20 || true
fi

# --- Dry-run test ---
echo ""
echo "--- Dry-run: should produce no writes ---"
BEFORE_DRY=$(find "$TARGET" -type f | sort | xargs md5sum 2>/dev/null || find "$TARGET" -type f | sort | xargs sha256sum)
bash "$BOOTSTRAP" --repo acme/test-cold-start --dry-run --force "$TARGET" > $RUN_TMP/bootstrap-dryrun.log 2>&1
AFTER_DRY=$(find "$TARGET" -type f | sort | xargs md5sum 2>/dev/null || find "$TARGET" -type f | sort | xargs sha256sum)

if [[ "$BEFORE_DRY" == "$AFTER_DRY" ]]; then
  pass "dry-run: no files written"
else
  fail "dry-run: files were modified"
fi

# Verify dry-run output contains [dry-run] lines
if grep -q "\[dry-run\]" $RUN_TMP/bootstrap-dryrun.log; then
  pass "dry-run output contains [dry-run] annotations"
else
  fail "dry-run output missing [dry-run] annotations"
fi

# --- SubagentStop hook wiring (D#2232) ---
echo ""
echo "--- SubagentStop hook: registered command targets the adapter ---"

STOP_CMD_COUNT_ADAPTER=$(python3 -c "
import json
s = json.load(open('$TARGET/.claude/settings.json'))
n = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        if isinstance(h, dict) and h.get('command', '').rstrip('\"').endswith('/scripts/subagent-stop-hook.sh'):
            n += 1
print(n)
")
STOP_CMD_COUNT_STALE=$(python3 -c "
import json
s = json.load(open('$TARGET/.claude/settings.json'))
n = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        if isinstance(h, dict) and h.get('command', '').rstrip('\"').endswith('/scripts/post-agent-hook.sh'):
            n += 1
print(n)
")

if [[ "$STOP_CMD_COUNT_ADAPTER" -eq 1 ]]; then
  pass "SubagentStop registers exactly one scripts/subagent-stop-hook.sh entry"
else
  fail "expected exactly 1 subagent-stop-hook.sh SubagentStop entry, found $STOP_CMD_COUNT_ADAPTER"
fi

if [[ "$STOP_CMD_COUNT_STALE" -eq 0 ]]; then
  pass "SubagentStop has no post-agent-hook.sh entry"
else
  fail "found $STOP_CMD_COUNT_STALE stale post-agent-hook.sh SubagentStop entries"
fi

# --- Migration: an already-bootstrapped project with the stale wiring ---
echo ""
echo "--- Migration: stale post-agent-hook.sh entry gets replaced, not duplicated ---"

MIGRATE_TARGET="$RUN_TMP/test-cold-start-migrate"
rm -rf "$MIGRATE_TARGET"
mkdir -p "$MIGRATE_TARGET/.claude"
git -C "$MIGRATE_TARGET" init -q
cat > "$MIGRATE_TARGET/.claude/settings.json" <<'EOF'
{
  "hooks": {
    "SubagentStop": [
      {"matcher": ".*", "hooks": [{"type": "command", "command": "bash \"$CLAUDE_PROJECT_DIR/scripts/post-agent-hook.sh\""}]}
    ]
  }
}
EOF

bash "$BOOTSTRAP" --repo acme/test-cold-start-migrate --force "$MIGRATE_TARGET" > $RUN_TMP/bootstrap-migrate.log 2>&1

MIGRATE_ADAPTER_COUNT=$(python3 -c "
import json
s = json.load(open('$MIGRATE_TARGET/.claude/settings.json'))
n = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        if isinstance(h, dict) and 'subagent-stop-hook.sh' in h.get('command', ''):
            n += 1
print(n)
")
MIGRATE_STALE_COUNT=$(python3 -c "
import json
s = json.load(open('$MIGRATE_TARGET/.claude/settings.json'))
n = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        if isinstance(h, dict) and 'post-agent-hook.sh' in h.get('command', ''):
            n += 1
print(n)
")

if [[ "$MIGRATE_ADAPTER_COUNT" -eq 1 ]]; then
  pass "migration: exactly one subagent-stop-hook.sh entry after bootstrapping a stale project"
else
  fail "migration: expected 1 subagent-stop-hook.sh entry, found $MIGRATE_ADAPTER_COUNT"
fi

if [[ "$MIGRATE_STALE_COUNT" -eq 0 ]]; then
  pass "migration: stale post-agent-hook.sh entry was removed, not left alongside"
else
  fail "migration: stale post-agent-hook.sh entry still present ($MIGRATE_STALE_COUNT)"
fi

# --- Idempotency: registering twice on a fresh target yields one entry ---
echo ""
echo "--- Idempotency: SubagentStop entry count stays at 1 across repeated bootstrap ---"

IDEMPOTENT_ADAPTER_COUNT=$(python3 -c "
import json
s = json.load(open('$TARGET/.claude/settings.json'))
n = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        if isinstance(h, dict) and 'subagent-stop-hook.sh' in h.get('command', ''):
            n += 1
print(n)
")
# $TARGET was already bootstrapped once above and re-run with --force earlier
# in this file (the byte-for-byte idempotency check) -- confirm the
# SubagentStop entry count specifically, not just overall file equality.
if [[ "$IDEMPOTENT_ADAPTER_COUNT" -eq 1 ]]; then
  pass "idempotency: exactly 1 subagent-stop-hook.sh entry after repeated bootstrap runs"
else
  fail "idempotency: expected 1 subagent-stop-hook.sh entry, found $IDEMPOTENT_ADAPTER_COUNT"
fi

# --- Coexistence: install-sandbox-hook.sh must not disturb the telemetry entry ---
echo ""
echo "--- Coexistence: telemetry hook and dial-audit hook both survive ---"

bash "$TARGET/scripts/install-sandbox-hook.sh" > $RUN_TMP/install-sandbox-hook.log 2>&1

COEXIST_COUNTS=$(python3 -c "
import json
s = json.load(open('$TARGET/.claude/settings.json'))
adapter = 0
dial_audit = 0
for e in s.get('hooks', {}).get('SubagentStop', []):
    for h in e.get('hooks', []) or []:
        cmd = h.get('command', '') if isinstance(h, dict) else ''
        if 'subagent-stop-hook.sh' in cmd:
            adapter += 1
        if 'subagent_stop_dial_audit.py' in cmd:
            dial_audit += 1
print(f'{adapter} {dial_audit}')
")
COEXIST_ADAPTER_COUNT=$(echo "$COEXIST_COUNTS" | cut -d' ' -f1)
COEXIST_DIAL_AUDIT_COUNT=$(echo "$COEXIST_COUNTS" | cut -d' ' -f2)

if [[ "$COEXIST_ADAPTER_COUNT" -eq 1 ]]; then
  pass "coexistence: telemetry subagent-stop-hook.sh entry still present after install-sandbox-hook.sh"
else
  fail "coexistence: expected 1 subagent-stop-hook.sh entry, found $COEXIST_ADAPTER_COUNT"
fi

if [[ "$COEXIST_DIAL_AUDIT_COUNT" -ge 1 ]]; then
  pass "coexistence: subagent_stop_dial_audit.py entry present after install-sandbox-hook.sh"
else
  fail "coexistence: subagent_stop_dial_audit.py entry missing"
fi

# --- .gitignore (D#2235) ---
echo ""
echo "--- .gitignore: installed after bootstrap ---"
assert_file "$TARGET/.gitignore"

echo ""
echo "--- .gitignore: ignores actually take effect ---"
# Commit the bootstrap output BEFORE checking git status (D#2249). In an
# uncommitted repo, the whole of an untracked fx_engine/ collapses into a
# single "?? fx_engine/" entry regardless of any ignore rule, so checking
# git status against an uncommitted target passes whether or not the
# .gitignore works. Committing first makes fx_engine/ tracked, so a later
# untracked fx_engine/__pycache__/ surfaces as its own entry that a working
# .gitignore actually has to suppress.
git -C "$TARGET" add -A
git -C "$TARGET" -c user.email=test@example.invalid -c user.name=test commit -qm 'bootstrap output'
# Precondition — without this the check below is vacuous (D#2249).
if ! git -C "$TARGET" rev-parse --verify -q HEAD >/dev/null \
   || [[ -z "$(git -C "$TARGET" ls-files fx_engine/spawn_templates)" ]]; then
  fail "AC3 precondition: \$TARGET must have a commit with fx_engine/ tracked, or this check cannot fail"
else
  mkdir -p "$TARGET/fx_engine/__pycache__"
  touch "$TARGET/fx_engine/__pycache__/x.pyc"
  if git -C "$TARGET" status --porcelain | grep -q pycache; then
    fail "__pycache__ shows up in git status despite installed .gitignore"
  else
    pass "__pycache__ is ignored by the installed .gitignore"
  fi
  # Order-independent cross-check: fails cleanly on pre-fix source without
  # depending on git status's untracked-directory collapsing behaviour.
  if git -C "$TARGET" check-ignore -q fx_engine/__pycache__/x.pyc; then
    pass "git check-ignore confirms fx_engine/__pycache__/x.pyc is ignored"
  else
    fail "git check-ignore does not consider fx_engine/__pycache__/x.pyc ignored"
  fi
  rm -rf "$TARGET/fx_engine/__pycache__"
fi

echo ""
echo "--- .gitignore: exactly one managed block after repeated bootstrap runs ---"
GI_MARKER_COUNT=$(grep -c 'AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START' "$TARGET/.gitignore" || true)
if [[ "$GI_MARKER_COUNT" -eq 1 ]]; then
  pass "exactly one managed .gitignore block in $TARGET/.gitignore"
else
  fail "expected exactly 1 managed .gitignore block, found $GI_MARKER_COUNT"
fi

echo ""
echo "--- .gitignore: pre-existing adopter rules are preserved, in order ---"
GI_CUSTOM_TARGET="$RUN_TMP/test-cold-start-gitignore-custom"
rm -rf "$GI_CUSTOM_TARGET"
mkdir -p "$GI_CUSTOM_TARGET"
git -C "$GI_CUSTOM_TARGET" init -q
echo "my-custom-rule/" > "$GI_CUSTOM_TARGET/.gitignore"
bash "$BOOTSTRAP" --repo acme/test-cold-start-gitignore-custom "$GI_CUSTOM_TARGET" > $RUN_TMP/bootstrap-gitignore-custom.log 2>&1
GI_CUSTOM_FIRST_LINE=$(head -1 "$GI_CUSTOM_TARGET/.gitignore")
if [[ "$GI_CUSTOM_FIRST_LINE" == "my-custom-rule/" ]]; then
  pass "pre-existing .gitignore rule stays at line 1 after bootstrap"
else
  fail "pre-existing .gitignore rule was disturbed — line 1 is: $GI_CUSTOM_FIRST_LINE"
fi

echo ""
echo "--- .gitignore: never clobbers a target that already carries the block ---"
cp "$TARGET/.gitignore" $RUN_TMP/gitignore-before-reclobber-check
bash "$BOOTSTRAP" --repo acme/test-cold-start --force "$TARGET" > $RUN_TMP/bootstrap-gitignore-reclobber.log 2>&1
if diff -q $RUN_TMP/gitignore-before-reclobber-check "$TARGET/.gitignore" > /dev/null; then
  pass "re-running bootstrap on a target with the managed block leaves .gitignore byte-identical"
else
  fail "re-running bootstrap changed a .gitignore that already carried the managed block"
fi

echo ""
echo "--- .gitignore: --dry-run writes nothing ---"
GI_DRY_TARGET="$RUN_TMP/test-cold-start-gitignore-dry"
rm -rf "$GI_DRY_TARGET"
mkdir -p "$GI_DRY_TARGET"
git -C "$GI_DRY_TARGET" init -q
bash "$BOOTSTRAP" --repo acme/test-cold-start-gitignore-dry --dry-run "$GI_DRY_TARGET" > $RUN_TMP/bootstrap-gitignore-dry.log 2>&1
if [[ -f "$GI_DRY_TARGET/.gitignore" ]]; then
  fail "--dry-run wrote $GI_DRY_TARGET/.gitignore"
else
  pass "--dry-run wrote no .gitignore"
fi

echo ""
echo "--- .gitignore template: classification documented ---"
GITIGNORE_TEMPLATE_PATH="$REPO_ROOT/loop-bootstrap/templates/.gitignore.template"
if grep -qi 'commit' "$GITIGNORE_TEMPLATE_PATH" && grep -qi 'never commit' "$GITIGNORE_TEMPLATE_PATH"; then
  pass "gitignore template documents the commit vs. never-commit classification"
else
  fail "gitignore template is missing the commit / never-commit classification header"
fi

echo ""
echo "--- .gitignore template: symlink and anchoring spellings survive ---"
if grep -qx '\.autonomous-team/blackboard' "$GITIGNORE_TEMPLATE_PATH"; then
  pass "template carries slashless .autonomous-team/blackboard (matches symlink form)"
else
  fail "template is missing the slashless .autonomous-team/blackboard entry"
fi
if grep -qx '/blackboard' "$GITIGNORE_TEMPLATE_PATH"; then
  pass "template carries anchored /blackboard (does not swallow fx_engine/blackboard.py)"
else
  fail "template is missing the anchored /blackboard entry"
fi

# --- Read-only source tree (D#2249) ---
echo ""
echo "--- bootstrap runs from a read-only source tree ---"
# Regression for the mode-propagation defect: cp/rsync inherit the source
# tree's permission bits, so bootstrap.sh writing into a file it just copied
# from a read-only source (a verify_tree_build tree, a Nix store path, a
# restrictive CI checkout) used to fail. A cheaper "every installed file
# ends up writable" assertion would pass vacuously against any normal
# checkout, where the sources are already writable — exactly the defect
# class this Discussion exists to stop us shipping — so this clones HEAD
# read-only and runs a real bootstrap from it, the smallest form that can
# actually fail. Cloning HEAD (not the working tree) means uncommitted local
# edits aren't exercised here — fine for CI and for this PR's own branch.
RO_SRC="$RUN_TMP/test-cold-start-ro-src"
RO_TARGET="$RUN_TMP/test-cold-start-ro-target"
rm -rf "$RO_SRC" "$RO_TARGET"
git clone --quiet --shared --revision="$(git -C "$REPO_ROOT" rev-parse HEAD)" "$REPO_ROOT" "$RO_SRC"
find "$RO_SRC" -type f -not -path '*/.git/*' -exec chmod a-w {} +
mkdir -p "$RO_TARGET"
git -C "$RO_TARGET" init -q

RO_RC=0
bash "$RO_SRC/loop-bootstrap/bootstrap.sh" --repo acme/ro-src "$RO_TARGET" > "$RUN_TMP/bootstrap-ro-src.log" 2>&1 || RO_RC=$?
if [[ "$RO_RC" -eq 0 ]]; then
  pass "bootstrap.sh exits 0 when run from a read-only source tree"
else
  fail "bootstrap.sh exited $RO_RC from a read-only source tree (see $RUN_TMP/bootstrap-ro-src.log)"
fi

RO_REPO_FIELD=$(python3 -c "
import json
try:
    print(json.load(open('$RO_TARGET/.autonomous-team/config.json'))['repo'])
except Exception as e:
    print('ERROR: ' + str(e))
" 2>/dev/null)
if [[ "$RO_REPO_FIELD" == "acme/ro-src" ]]; then
  pass "config.json is readable and carries the repo field after a read-only-source bootstrap"
else
  fail "config.json missing/unreadable after read-only-source bootstrap (got: $RO_REPO_FIELD)"
fi

# Restore write bits so /tmp cleanup (and a re-run of this suite) doesn't choke on it.
chmod -R u+w "$RO_SRC" 2>/dev/null || true

# --- Clash preflight (safe-installer A1) ---
# A repo that already has files the engine would replace must be refused
# before anything is written. Fixture: a typical Python project whose own
# files share names with engine files.
echo ""
echo "--- Clash preflight ---"

PF_RC=0
PF_CLASH="$RUN_TMP/pf-clash"
PF_FRESH="$RUN_TMP/pf-fresh"

pf_make_fixture() {
  local dir="$1"
  rm -rf "$dir"
  mkdir -p "$dir/scripts" "$dir/fx_engine" "$dir/.claude/commands"
  git -C "$dir" init -q
  printf '#!/bin/sh\necho "my own setup"\n' > "$dir/scripts/setup-dev.sh"
  printf '#!/bin/sh\necho "my build"\n' > "$dir/scripts/build.sh"
  printf 'print("my server")\n' > "$dir/fx_engine/server.py"
  printf '# my own command\n' > "$dir/.claude/commands/start-the-day.md"
  printf 'flask==3.0\n' > "$dir/requirements.txt"
}

# Hash of every file outside .git, so "nothing written" is an exact claim.
pf_tree_hash() {
  (cd "$1" && find . -path ./.git -prune -o -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}

# 1. Clashing files: refused, exit 3, every path named, nothing written.
pf_make_fixture "$PF_CLASH"
PF_BEFORE="$(pf_tree_hash "$PF_CLASH")"
bash "$BOOTSTRAP" --repo acme/pf-clash "$PF_CLASH" > "$RUN_TMP/pf-clash.out" 2> "$RUN_TMP/pf-clash.err" || PF_RC=$?
if [[ "$PF_RC" -eq 3 ]]; then
  pass "preflight: clashing repo exits 3"
else
  fail "preflight: clashing repo exited $PF_RC, expected 3"
fi
for p in scripts/setup-dev.sh fx_engine/server.py .claude/commands/start-the-day.md; do
  if grep -qx "  $p" "$RUN_TMP/pf-clash.err"; then
    pass "preflight: clash list names $p"
  else
    fail "preflight: clash list is missing $p"
  fi
done
if grep -q "requirements.txt\|scripts/build.sh" "$RUN_TMP/pf-clash.err"; then
  fail "preflight: listed a file that is not a clash (requirements.txt or scripts/build.sh)"
else
  pass "preflight: requirements.txt and non-engine files are not listed as clashes"
fi
if [[ "$(pf_tree_hash "$PF_CLASH")" == "$PF_BEFORE" ]]; then
  pass "preflight: a refused install wrote nothing (tree hash unchanged)"
else
  fail "preflight: a refused install changed the target"
fi
if [[ ! -e "$PF_CLASH/.autonomous-team" && ! -e "$PF_CLASH/CLAUDE.md" && ! -e "$PF_CLASH/hooks" ]]; then
  pass "preflight: no .autonomous-team, CLAUDE.md or hooks/ created by a refused install"
else
  fail "preflight: a refused install created files"
fi

# --dry-run prints the plan including the clashes, writes nothing, and
# reports the same exit code a real run would.
PF_RC=0
bash "$BOOTSTRAP" --repo acme/pf-clash --dry-run "$PF_CLASH" > "$RUN_TMP/pf-dry.out" 2> "$RUN_TMP/pf-dry.err" || PF_RC=$?
if [[ "$PF_RC" -eq 3 ]] && grep -q "replaced: scripts/setup-dev.sh" "$RUN_TMP/pf-dry.out" \
   && grep -q "scripts/setup-dev.sh" "$RUN_TMP/pf-dry.err"; then
  pass "preflight: --dry-run prints the clashes and exits 3"
else
  fail "preflight: --dry-run did not report the clashes (rc=$PF_RC)"
fi
if [[ "$(pf_tree_hash "$PF_CLASH")" == "$PF_BEFORE" ]]; then
  pass "preflight: --dry-run wrote nothing"
else
  fail "preflight: --dry-run changed the target"
fi

# 3. Fresh empty repo: installs exactly as before.
rm -rf "$PF_FRESH"
mkdir -p "$PF_FRESH"
git -C "$PF_FRESH" init -q
PF_RC=0
bash "$BOOTSTRAP" --repo acme/pf-fresh "$PF_FRESH" > "$RUN_TMP/pf-fresh.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 ]]; then
  pass "preflight: fresh empty repo installs (exit 0)"
else
  fail "preflight: fresh empty repo exited $PF_RC"
fi
if grep -q "0 existing file(s) would be replaced" "$RUN_TMP/pf-fresh.out"; then
  pass "preflight: fresh repo reports no clashes"
else
  fail "preflight: fresh repo did not report 0 clashes"
fi
assert_file "$PF_FRESH/scripts/setup-dev.sh"
assert_file "$PF_FRESH/.autonomous-team/engine-install.json"
if [[ ! -e "$PF_FRESH/.autonomous-team/adopted-originals" ]]; then
  pass "preflight: fresh install saves no originals"
else
  fail "preflight: fresh install created adopted-originals/"
fi

# 2. Identical files are not clashes: put the engine's own installed copies
# (same --repo, so the identifier rewrite matches) into a fixture repo.
PF_SAME="$RUN_TMP/pf-same"
rm -rf "$PF_SAME"
mkdir -p "$PF_SAME/scripts" "$PF_SAME/fx_engine" "$PF_SAME/.claude/commands"
git -C "$PF_SAME" init -q
cp "$PF_FRESH/scripts/setup-dev.sh" "$PF_SAME/scripts/setup-dev.sh"
cp "$PF_FRESH/fx_engine/server.py" "$PF_SAME/fx_engine/server.py"
cp "$PF_FRESH/.claude/commands/start-the-day.md" "$PF_SAME/.claude/commands/start-the-day.md"
printf 'flask==3.0\n' > "$PF_SAME/requirements.txt"
PF_RC=0
bash "$BOOTSTRAP" --repo acme/pf-fresh "$PF_SAME" > "$RUN_TMP/pf-same.out" 2> "$RUN_TMP/pf-same.err" || PF_RC=$?
if [[ "$PF_RC" -eq 0 ]]; then
  pass "preflight: identical engine files are not a clash (exit 0)"
else
  fail "preflight: identical engine files exited $PF_RC (see $RUN_TMP/pf-same.err)"
fi
if [[ "$(cat "$PF_SAME/requirements.txt")" == "flask==3.0" ]]; then
  pass "preflight: user requirements.txt kept"
else
  fail "preflight: user requirements.txt changed"
fi

# 4. --adopt: the engine's files take over the listed paths, originals saved.
PF_RC=0
bash "$BOOTSTRAP" --repo acme/pf-clash --adopt "$PF_CLASH" > "$RUN_TMP/pf-adopt.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 ]]; then
  pass "preflight: --adopt installs over the clashes (exit 0)"
else
  fail "preflight: --adopt exited $PF_RC (see $RUN_TMP/pf-adopt.out)"
fi
if ! grep -q "my own setup" "$PF_CLASH/scripts/setup-dev.sh"; then
  pass "preflight: --adopt replaced the clashing file with the engine's"
else
  fail "preflight: --adopt left the user's file in place"
fi
if grep -q "my own setup" "$(bkp $PF_CLASH scripts/setup-dev.sh)" \
   && grep -q 'print("my server")' "$(bkp $PF_CLASH fx_engine/server.py)" \
   && grep -q "my own command" "$(bkp $PF_CLASH .claude/commands/start-the-day.md)"; then
  pass "preflight: --adopt saved the originals"
else
  fail "preflight: --adopt did not save the originals"
fi
if grep -q "my build" "$PF_CLASH/scripts/build.sh"; then
  pass "preflight: --adopt left the user's non-clashing file alone"
else
  fail "preflight: --adopt touched scripts/build.sh"
fi

# Re-running over an install made by the engine is an update, not a clash.
PF_RC=0
bash "$BOOTSTRAP" --repo acme/pf-clash "$PF_CLASH" > "$RUN_TMP/pf-rerun.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 ]]; then
  pass "preflight: re-running over an adopted install is not a clash"
else
  fail "preflight: re-run exited $PF_RC"
fi

# --- Update signal must be strong; backups in update mode; wrong-kind paths ---
pf_run() { # <dir> [flags...] -> sets PF_RC, output in $RUN_TMP/pf-run.out
  local dir="$1"; shift
  PF_RC=0
  bash "$BOOTSTRAP" --repo acme/pf-clash "$@" "$dir" > "$RUN_TMP/pf-run.out" 2>&1 || PF_RC=$?
}
pf_expect_refused() { # <label> <dir>
  local before; before="$(pf_tree_hash "$2")"
  pf_run "$2"
  if [[ "$PF_RC" -eq 3 && "$(pf_tree_hash "$2")" == "$before" ]]; then
    pass "preflight: $1 -> refused, exit 3, nothing written"
  else
    fail "preflight: $1 -> rc=$PF_RC or tree changed"
  fi
}
MARKER='<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->'

D="$RUN_TMP/pf-prose"; pf_make_fixture "$D"
printf 'Docs: the installer looks for %s in this file.\n' "$MARKER" > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_commit": "abc123"}\n' > "$D/.autonomous-team/engine-install.json"
pf_expect_refused "marker mentioned in prose" "$D"

D="$RUN_TMP/pf-emptyjson"; pf_make_fixture "$D"
printf '%s\n' "$MARKER" > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{}\n' > "$D/.autonomous-team/engine-install.json"
pf_expect_refused "empty {} engine-install.json" "$D"

D="$RUN_TMP/pf-leftover"; pf_make_fixture "$D"
printf '# mine\n' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_commit": "abc123"}\n' > "$D/.autonomous-team/engine-install.json"
pf_expect_refused "engine removed, install record left behind (no marker)" "$D"

D="$RUN_TMP/pf-leftover2"; pf_make_fixture "$D"
printf '%s\n' "$MARKER" > "$D/CLAUDE.md"
pf_expect_refused "engine removed, CLAUDE.md block left behind (no install record)" "$D"

# A genuine installed repo is an update: not refused, but replaced files are saved.
D="$RUN_TMP/pf-update"; pf_make_fixture "$D"
printf '%s\n%s\n' "$MARKER" '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_commit": "abc123"}\n' > "$D/.autonomous-team/engine-install.json"
pf_run "$D"
if [[ "$PF_RC" -eq 0 ]] && grep -q 'print("my server")' "$(bkp $D fx_engine/server.py)" \
   && ! grep -q 'print("my server")' "$D/fx_engine/server.py"; then
  pass "preflight: update mode replaces but backs up the differing file"
else
  fail "preflight: update mode rc=$PF_RC or no backup (see $RUN_TMP/pf-run.out)"
fi
if grep -qE "cp -a \.autonomous-team/adopted-originals/[^ ]+/\. \." "$RUN_TMP/pf-run.out"; then
  pass "preflight: output prints the restore command"
else
  fail "preflight: output lacks the restore command"
fi

D="$RUN_TMP/pf-update-adopt"; pf_make_fixture "$D"
printf '%s\n%s\n' "$MARKER" '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_commit": "abc123"}\n' > "$D/.autonomous-team/engine-install.json"
pf_run "$D" --adopt
if [[ "$PF_RC" -eq 0 ]] && grep -q "my own setup" "$(bkp $D scripts/setup-dev.sh)"; then
  pass "preflight: --adopt on an installed repo saves originals"
else
  fail "preflight: --adopt on an installed repo saved nothing (rc=$PF_RC)"
fi

# A tarball install (the cloud runner) records engine_commit null but keeps its
# engine_version: that is still an update, and a clash-free one.
D="$RUN_TMP/pf-update-nullcommit"; pf_make_fixture "$D"
printf '%s\n%s\n' "$MARKER" '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_version": "0.3.0", "engine_commit": null, "source": "plugin"}\n' > "$D/.autonomous-team/engine-install.json"
pf_run "$D"
if [[ "$PF_RC" -eq 0 ]] && grep -q 'print("my server")' "$(bkp $D fx_engine/server.py)" \
   && ! grep -q 'print("my server")' "$D/fx_engine/server.py"; then
  pass "preflight: null commit + engine_version + marker is an update (replaced, original saved)"
else
  fail "preflight: null-commit install rc=$PF_RC (see $RUN_TMP/pf-run.out)"
fi

D="$RUN_TMP/pf-nullcommit-noversion"; pf_make_fixture "$D"
printf '%s\n%s\n' "$MARKER" '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_version": null, "engine_commit": null}\n' > "$D/.autonomous-team/engine-install.json"
pf_expect_refused "null commit and no engine_version" "$D"

D="$RUN_TMP/pf-nullcommit-nomarker"; pf_make_fixture "$D"
printf '# mine\n' > "$D/CLAUDE.md"
mkdir -p "$D/.autonomous-team"; printf '{"engine_version": "0.3.0", "engine_commit": null}\n' > "$D/.autonomous-team/engine-install.json"
pf_expect_refused "engine_version recorded but no Team Lead marker" "$D"

# LOOP_BOOTSTRAP_ENGINE_COMMIT stamps a tarball install (no .git) when it is a
# full lowercase 40-hex sha, and is ignored otherwise.
PF_TARBALL="$RUN_TMP/pf-tarball-engine"; rm -rf "$PF_TARBALL"; mkdir -p "$PF_TARBALL"
(cd "$REPO_ROOT" && git ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$PF_TARBALL"
pf_stamp() { # <label> <env value> -> prints engine_commit of the written record
  local d="$RUN_TMP/pf-stamp-$1"; rm -rf "$d"; mkdir -p "$d"
  git -C "$d" init -q
  LOOP_BOOTSTRAP_ENGINE_COMMIT="$2" bash "$PF_TARBALL/loop-bootstrap/bootstrap.sh" --repo acme/pf-clash "$d" > "$RUN_TMP/pf-stamp-$1.out" 2>&1 || true
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("engine_commit"))' "$d/.autonomous-team/engine-install.json" 2>/dev/null
}
PF_SHA="0123456789abcdef0123456789abcdef01234567"
if [[ "$(pf_stamp good "$PF_SHA")" == "$PF_SHA" ]]; then
  pass "preflight: LOOP_BOOTSTRAP_ENGINE_COMMIT is stamped when a valid sha"
else
  fail "preflight: valid LOOP_BOOTSTRAP_ENGINE_COMMIT not stamped (see $RUN_TMP/pf-stamp-good.out)"
fi
for bad in "abc123" "${PF_SHA^^}" "${PF_SHA}0" "not-a-sha"; do
  if [[ "$(pf_stamp bad "$bad")" == "None" ]]; then
    pass "preflight: malformed LOOP_BOOTSTRAP_ENGINE_COMMIT '$bad' is ignored"
  else
    fail "preflight: malformed LOOP_BOOTSTRAP_ENGINE_COMMIT '$bad' was stamped"
  fi
done

# No duplicate paths in the clash list.
D="$RUN_TMP/pf-dedupe"; pf_make_fixture "$D"
pf_run "$D" --dry-run
if [[ -z "$(grep 'replaced:' "$RUN_TMP/pf-run.out" | sort | uniq -d)" ]]; then
  pass "preflight: clash list has no duplicates"
else
  fail "preflight: clash list has duplicate entries"
fi

# A directory where the engine puts a file, and a file where it needs a directory:
# refused before any write, even with --adopt.
D="$RUN_TMP/pf-dirinway"; pf_make_fixture "$D"
rm "$D/scripts/setup-dev.sh"; mkdir -p "$D/scripts/setup-dev.sh"; printf 'x\n' > "$D/scripts/setup-dev.sh/keep"
BEFORE="$(pf_tree_hash "$D")"
pf_run "$D" --adopt
if [[ "$PF_RC" -eq 3 && "$(pf_tree_hash "$D")" == "$BEFORE" ]] && grep -q "scripts/setup-dev.sh" "$RUN_TMP/pf-run.out"; then
  pass "preflight: directory in the way is refused even with --adopt, nothing written"
else
  fail "preflight: directory in the way rc=$PF_RC or tree changed"
fi

D="$RUN_TMP/pf-fileinway"; pf_make_fixture "$D"
rm -rf "$D/fx_engine"; printf 'i am a file\n' > "$D/fx_engine"
BEFORE="$(pf_tree_hash "$D")"
pf_run "$D" --adopt
if [[ "$PF_RC" -eq 3 && "$(pf_tree_hash "$D")" == "$BEFORE" ]] && grep -q "fx_engine" "$RUN_TMP/pf-run.out"; then
  pass "preflight: file where a directory is needed is refused even with --adopt, nothing written"
else
  fail "preflight: file in the way rc=$PF_RC or tree changed"
fi

# --- Ownership manifest (safe-installer A2) ---
# bootstrap records every file it writes in .autonomous-team/engine-files.json
# (path + sha256). Update replaces what the engine owns and the user has not
# touched, backs up what the user changed, and refuses what the engine does
# not own. Uninstall removes only owned, unchanged files. A manifest that is
# missing or corrupt is treated as absent: the A1 rules apply.
echo ""
echo "--- Ownership manifest ---"

MF_REL=".autonomous-team/engine-files.json"
mf_run() { # <dir> [flags...] -> sets PF_RC, output in $RUN_TMP/mf-run.out
  local dir="$1"; shift
  PF_RC=0
  bash "$BOOTSTRAP" --repo acme/mf-own "$@" "$dir" > "$RUN_TMP/mf-run.out" 2>&1 || PF_RC=$?
}
# Rewrite the recorded sha256 of <rel> to match what is on disk now (simulates
# "the engine installed this exact content earlier").
mf_record_current() { # <dir> <rel>
  python3 - "$1" "$2" <<'MF_REC_PY'
import hashlib, json, sys
d, rel = sys.argv[1:3]
p = d + "/.autonomous-team/engine-files.json"
m = json.load(open(p))
h = hashlib.sha256(open(d + "/" + rel, "rb").read()).hexdigest()
for e in m["files"]:
    if e["path"] == rel:
        e["sha256"] = h
json.dump(m, open(p, "w"), indent=1)
MF_REC_PY
}
mf_drop_entry() { # <dir> <rel>
  python3 - "$1" "$2" <<'MF_DROP_PY'
import json, sys
d, rel = sys.argv[1:3]
p = d + "/.autonomous-team/engine-files.json"
m = json.load(open(p))
m["files"] = [e for e in m["files"] if e["path"] != rel]
json.dump(m, open(p, "w"), indent=1)
MF_DROP_PY
}
# One real install (a repo with a file of the user's own); every scenario starts
# from a byte-for-byte copy of it, so the suite does not pay for a dozen installs.
MF_BASE="$RUN_TMP/mf-base"
mf_install() { # <dir>
  local dir="$1"
  if [[ ! -d "$MF_BASE" ]]; then
    mkdir -p "$MF_BASE/scripts"; git -C "$MF_BASE" init -q
    printf '#!/bin/sh\necho "my build"\n' > "$MF_BASE/scripts/build.sh"
    mf_run "$MF_BASE"
    MF_BASE_RC="$PF_RC"
  fi
  rm -rf "$dir"; cp -a "$MF_BASE" "$dir"
  PF_RC="$MF_BASE_RC"
}

# 1. The manifest is written, parses, and is complete.
MF1="$MF_BASE"
mf_install "$RUN_TMP/mf-seed"
if [[ "$PF_RC" -eq 0 && -f "$MF1/$MF_REL" ]]; then
  pass "manifest: a fresh install writes $MF_REL"
else
  fail "manifest: fresh install rc=$PF_RC, manifest present: $([[ -f "$MF1/$MF_REL" ]] && echo yes || echo no)"
fi
MF_CHECK="$(python3 - "$MF1" <<'MF_CHECK_PY'
import hashlib, json, os, sys
d = sys.argv[1]
m = json.load(open(d + "/.autonomous-team/engine-files.json"))
listed = {e["path"]: e["sha256"] for e in m["files"]}
problems = []
if m.get("schema") != 1:
    problems.append("schema")
# every recorded sha matches the bytes on disk
for p, h in listed.items():
    f = os.path.join(d, p)
    if not os.path.isfile(f) or hashlib.sha256(open(f, "rb").read()).hexdigest() != h:
        problems.append("stale:" + p)
# every regular file under the payload trees is recorded (complete)
missing = []
for tree in ("fx_engine", "scripts", "hooks", ".claude/agents", ".claude/commands"):
    for root, dirs, files in os.walk(os.path.join(d, tree)):
        dirs[:] = [x for x in dirs if x != "__pycache__"]
        for n in files:
            rel = os.path.relpath(os.path.join(root, n), d)
            if os.path.islink(os.path.join(d, rel)) or rel == "scripts/build.sh":
                continue
            if rel not in listed:
                missing.append(rel)
if missing:
    problems.append("unlisted:" + ",".join(sorted(missing)[:5]))
if "scripts/build.sh" in listed:
    problems.append("the user's own scripts/build.sh is listed")
for need in ("scripts/uninstall-engine.sh", "fx_engine/server.py", ".claude/commands/update.md", "requirements.txt"):
    if need not in listed:
        problems.append("not listed:" + need)
srcs = {e["path"]: e for e in m["files"]}
if srcs["fx_engine/server.py"].get("source") != "fx_engine/server.py" or len(srcs["fx_engine/server.py"].get("source_sha256", "")) != 64:
    problems.append("no engine source recorded for fx_engine/server.py")
for never in ("CLAUDE.md", ".gitignore", ".claude/settings.json", ".autonomous-team/engine-install.json",
              ".autonomous-team/engine-files.json", ".autonomous-team/config.json"):
    if never in listed:
        problems.append("must not be listed:" + never)
print("ok" if not problems else "; ".join(problems))
MF_CHECK_PY
)"
if [[ "$MF_CHECK" == "ok" ]]; then
  pass "manifest: complete (every installed file listed, shas match disk, user's own file and merged files not listed)"
else
  fail "manifest: $MF_CHECK"
fi
cp "$MF1/$MF_REL" "$RUN_TMP/mf-first.json"
mf_run "$MF1"
if [[ "$PF_RC" -eq 0 ]] && cmp -s "$RUN_TMP/mf-first.json" "$MF1/$MF_REL"; then
  pass "manifest: a second run leaves the manifest byte-identical"
else
  fail "manifest: second run rc=$PF_RC or the manifest changed"
fi
mf_run "$MF1" --dry-run
if [[ "$PF_RC" -eq 0 ]] && cmp -s "$RUN_TMP/mf-first.json" "$MF1/$MF_REL"; then
  pass "manifest: --dry-run leaves the manifest alone"
else
  fail "manifest: --dry-run rc=$PF_RC or touched the manifest"
fi

# 2. Update replaces files the engine owns and the user has not changed.
MF2="$RUN_TMP/mf-update"
mf_install "$MF2"
printf '#!/bin/sh\necho "engine, older version"\n' > "$MF2/scripts/setup-dev.sh"
mf_record_current "$MF2" scripts/setup-dev.sh
mf_run "$MF2"
if [[ "$PF_RC" -eq 0 ]] && ! grep -q "older version" "$MF2/scripts/setup-dev.sh" \
   && ! grep -q "changed-by-you: scripts/setup-dev.sh" "$RUN_TMP/mf-run.out" \
   && grep -q "1 installed by the engine and unchanged, 0 installed by the engine but changed" "$RUN_TMP/mf-run.out"; then
  pass "update: an owned, unchanged file is replaced and not reported as the user's change"
else
  fail "update: owned unchanged file rc=$PF_RC or wrong report (see $RUN_TMP/mf-run.out)"
fi
# an owned agent file replaces without --force when unchanged
printf '# old agent\n' > "$MF2/.claude/agents/executor.md"
mf_record_current "$MF2" .claude/agents/executor.md
mf_run "$MF2"
if [[ "$PF_RC" -eq 0 ]] && ! grep -q "old agent" "$MF2/.claude/agents/executor.md"; then
  pass "update: an owned, unchanged agent file is updated without --force"
else
  fail "update: owned agent file not updated (rc=$PF_RC)"
fi

# 3. Update backs up and reports an owned file the user changed since.
MF3="$RUN_TMP/mf-changed"
mf_install "$MF3"
printf 'print("my edit")\n' >> "$MF3/fx_engine/server.py"
cp "$MF3/fx_engine/server.py" "$RUN_TMP/mf-server-edited.py"
mf_run "$MF3"
if [[ "$PF_RC" -eq 0 ]] \
   && grep -q "changed-by-you: fx_engine/server.py" "$RUN_TMP/mf-run.out" \
   && cmp -s "$RUN_TMP/mf-server-edited.py" "$(bkp $MF3 fx_engine/server.py)" \
   && ! grep -q 'my edit' "$MF3/fx_engine/server.py"; then
  pass "update: a user-changed owned file is backed up to adopted-originals/ and reported"
else
  fail "update: user-changed owned file rc=$PF_RC or no backup/report (see $RUN_TMP/mf-run.out)"
fi
# a user-changed owned agent file stays the user's (agents keep local overrides)
MF3B="$RUN_TMP/mf-changed-agent"
mf_install "$MF3B"
printf '\n# my team note\n' >> "$MF3B/.claude/agents/executor.md"
mf_run "$MF3B"
if [[ "$PF_RC" -eq 0 ]] && grep -q "my team note" "$MF3B/.claude/agents/executor.md"; then
  pass "update: a user-edited agent file is left in place (and not claimed as unchanged)"
else
  fail "update: user-edited agent file rc=$PF_RC or was overwritten"
fi

# 4. Update refuses a file the engine does not own.
MF4="$RUN_TMP/mf-foreign"
mf_install "$MF4"
printf '#!/bin/sh\necho "mine, not the engine'"'"'s"\n' > "$MF4/scripts/smoke-test.sh"
mf_drop_entry "$MF4" scripts/smoke-test.sh
MF4_BEFORE="$(pf_tree_hash "$MF4")"
mf_run "$MF4"
if [[ "$PF_RC" -eq 3 && "$(pf_tree_hash "$MF4")" == "$MF4_BEFORE" ]] \
   && grep -q "not installed by the engine" "$RUN_TMP/mf-run.out" && grep -q "scripts/smoke-test.sh" "$RUN_TMP/mf-run.out"; then
  pass "update: a file the engine does not own is refused (exit 3), nothing written"
else
  fail "update: non-owned file rc=$PF_RC or the tree changed"
fi
mf_run "$MF4" --adopt
if [[ "$PF_RC" -eq 0 ]] && grep -q "mine, not the engine" "$(bkp $MF4 scripts/smoke-test.sh)"; then
  pass "update: --adopt takes a non-owned file over after saving the original"
else
  fail "update: --adopt on a non-owned file rc=$PF_RC or no backup"
fi

# 5. Uninstall removes only owned, unchanged files.
MF5="$RUN_TMP/mf-uninstall"
mf_install "$MF5"
printf 'print("keep me")\n' >> "$MF5/fx_engine/db.py"
printf 'notes\n' > "$MF5/NOTES.md"
printf 'docs\n' > "$MF5/scripts/mine.sh"
UNINSTALL="$REPO_ROOT/scripts/uninstall-engine.sh"
BEFORE="$(pf_tree_hash "$MF5")"
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$MF5" > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$MF5")" == "$BEFORE" ]]; then
  pass "uninstall: without --apply it previews (exit 10) and writes nothing"
else
  fail "uninstall: preview rc=$PF_RC or changed the tree"
fi
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$MF5" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
UN_LEFT="$(cd "$MF5" && find fx_engine scripts hooks .claude/agents .claude/commands -type f 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' || true)"
if [[ "$PF_RC" -eq 0 && "$UN_LEFT" == "fx_engine/db.py scripts/build.sh scripts/mine.sh " \
   && -f "$MF5/NOTES.md" && -f "$MF5/CLAUDE.md" && -f "$MF5/.gitignore" ]] \
   && grep -q "kept (edited): fx_engine/db.py" "$RUN_TMP/mf-un.out"; then
  pass "uninstall: removes owned unchanged files; keeps the edited file, the user's own files and CLAUDE.md"
else
  fail "uninstall: rc=$PF_RC, left: $UN_LEFT"
fi
if python3 - "$MF5" <<'MF_UN_PY'
import json, sys
m = json.load(open(sys.argv[1] + "/.autonomous-team/engine-files.json"))
left = {e["path"] for e in m["files"]}
# the edited file stays listed; removed engine files (the template requirements.txt included) are gone
sys.exit(0 if "fx_engine/db.py" in left and not ({"fx_engine/server.py", "scripts/update-apply.sh", "requirements.txt"} & left) else 1)
MF_UN_PY
then
  pass "uninstall: the manifest keeps what was left behind and drops what was removed"
else
  fail "uninstall: manifest not trimmed to the kept file"
fi

# 6. A corrupt or missing manifest fails closed: treated as no manifest, A1 rules.
for variant in garbage wrong-schema traversal bad-sha duplicate empty; do
  D="$RUN_TMP/mf-bad-$variant"; mf_install "$D"
  case "$variant" in
    garbage) printf 'not json {{{' > "$D/$MF_REL" ;;
    wrong-schema) printf '{"schema": 2, "files": []}' > "$D/$MF_REL" ;;
    traversal) printf '{"schema":1,"files":[{"path":"../outside","sha256":"%064d"}]}' 0 > "$D/$MF_REL" ;;
    bad-sha) printf '{"schema":1,"files":[{"path":"fx_engine/server.py","sha256":"xyz"}]}' > "$D/$MF_REL" ;;
    duplicate) printf '{"schema":1,"files":[{"path":"a","sha256":"%064d"},{"path":"a","sha256":"%064d"}]}' 0 0 > "$D/$MF_REL" ;;
    empty) printf '{"schema":1,"files":[]}' > "$D/$MF_REL" ;;
  esac
  mf_run "$D" --dry-run
  if [[ "$PF_RC" -eq 0 ]] && grep -q "ownership manifest: corrupt" "$RUN_TMP/mf-run.out"; then
    pass "corrupt manifest ($variant): reported as corrupt and ignored"
  else
    fail "corrupt manifest ($variant): rc=$PF_RC, output: $(grep 'ownership manifest' "$RUN_TMP/mf-run.out")"
  fi
done

# Corrupt + no update signals: the A1 refusal applies, nothing written.
D="$RUN_TMP/mf-bad-refuse"; mf_install "$D"
printf 'not json {{{' > "$D/$MF_REL"
printf '# mine\n' > "$D/CLAUDE.md"          # no marker: A1 does not call this an update
printf 'print("mine")\n' > "$D/fx_engine/server.py"
BEFORE="$(pf_tree_hash "$D")"
mf_run "$D"
if [[ "$PF_RC" -eq 3 && "$(pf_tree_hash "$D")" == "$BEFORE" ]]; then
  pass "corrupt manifest: A1 rules apply (clash refused, exit 3, nothing written)"
else
  fail "corrupt manifest + clash rc=$PF_RC or tree changed"
fi
# Missing manifest on a genuinely installed repo: A1 update mode, with backups; the manifest is rebuilt.
D="$RUN_TMP/mf-missing"; mf_install "$D"
rm "$D/$MF_REL"
printf 'print("mine")\n' > "$D/fx_engine/server.py"
mf_run "$D"
if [[ "$PF_RC" -eq 0 && -f "$D/$MF_REL" ]] && grep -q 'print("mine")' "$(bkp $D fx_engine/server.py)"; then
  pass "missing manifest: A1 update rules apply (backup made) and the manifest is rebuilt"
else
  fail "missing manifest rc=$PF_RC or no backup/rebuild"
fi
# A corrupt manifest is kept as evidence when it is replaced.
D="$RUN_TMP/mf-bad-kept"; mf_install "$D"
printf 'not json {{{' > "$D/$MF_REL"
mf_run "$D"
if [[ "$PF_RC" -eq 0 ]] && grep -q "not json" "$(bkp $D $MF_REL)" && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$D/$MF_REL"; then
  pass "corrupt manifest: the bad copy is saved to adopted-originals/ and a valid manifest is written"
else
  fail "corrupt manifest: not preserved/replaced (rc=$PF_RC)"
fi
# Uninstall without a usable manifest removes nothing.
for variant in missing corrupt; do
  D="$RUN_TMP/mf-un-$variant"; mf_install "$D"
  if [[ "$variant" == missing ]]; then rm "$D/$MF_REL"; else printf 'junk' > "$D/$MF_REL"; fi
  BEFORE="$(pf_tree_hash "$D")"
  PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
  if [[ "$PF_RC" -eq 20 && "$(pf_tree_hash "$D")" == "$BEFORE" ]] && grep -q "reason=manifest_" "$RUN_TMP/mf-un.out"; then
    pass "uninstall: $variant manifest -> exit 20, nothing removed"
  else
    fail "uninstall: $variant manifest rc=$PF_RC or the tree changed"
  fi
done


# 7. Review findings: a crafted manifest, planted symlinks, backups that must not collide.
# 7a. A manifest that lists the user's own files with their real hashes deletes nothing.
CR="$RUN_TMP/mf-crafted"
rm -rf "$CR"; mkdir -p "$CR/src" "$CR/scripts" "$CR/.claude" "$CR/.autonomous-team"; git -C "$CR" init -q
printf 'print("mine")\n' > "$CR/src/mine.py"
printf '# my claude\n' > "$CR/CLAUDE.md"
printf 'node_modules\n' > "$CR/.gitignore"
printf '{"mine": true}\n' > "$CR/.claude/settings.json"
printf '#!/bin/sh\necho mine\n' > "$CR/scripts/mine.sh"
printf '#!/bin/sh\necho "my own update-apply"\n' > "$CR/scripts/update-apply.sh"
python3 - "$CR" "$REPO_ROOT" <<'MF_CRAFT_PY'
import hashlib, json, sys
d, eng = sys.argv[1:3]
h = lambda p: hashlib.sha256(open(p, "rb").read()).hexdigest()
files = [{"path": p, "sha256": h(d + "/" + p)} for p in
         ("src/mine.py", "CLAUDE.md", ".gitignore", ".claude/settings.json", ".git/config", "scripts/mine.sh")]
# a file at an engine path, with a source the engine really has but content that is not the engine's
files.append({"path": "scripts/update-apply.sh", "sha256": h(d + "/scripts/update-apply.sh"),
              "source": "scripts/update-apply.sh", "source_sha256": h(eng + "/scripts/update-apply.sh")})
json.dump({"schema": 1, "engine_commit": "x", "files": files}, open(d + "/.autonomous-team/engine-files.json", "w"))
MF_CRAFT_PY
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$CR" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
CR_OK=yes
for f in src/mine.py CLAUDE.md .gitignore .claude/settings.json .git/config scripts/mine.sh scripts/update-apply.sh; do
  [[ -f "$CR/$f" ]] || { CR_OK="missing $f"; break; }
done
if [[ "$PF_RC" -eq 0 && "$CR_OK" == yes ]]; then
  pass "uninstall: a crafted manifest deletes none of the user's files (source, CLAUDE.md, .gitignore, settings.json, .git/config, same-named engine path)"
else
  fail "uninstall: crafted manifest rc=$PF_RC, $CR_OK"
fi
# without --engine-root nothing is removed at all
PF_RC=0; bash "$UNINSTALL" --repo-root "$MF1" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 20 ]] && grep -q "reason=engine_root_missing" "$RUN_TMP/mf-un.out" && [[ -f "$MF1/fx_engine/server.py" ]]; then
  pass "uninstall: no --engine-root -> exit 20, nothing removed"
else
  fail "uninstall: missing --engine-root rc=$PF_RC"
fi

# 7b. A symlink planted at the temp name is never written through (bootstrap and uninstall).
D="$RUN_TMP/mf-tmplink"; mf_install "$D"
printf 'outside, keep\n' > "$RUN_TMP/mf-outside.txt"
ln -s "$RUN_TMP/mf-outside.txt" "$D/.autonomous-team/engine-files.json.tmp"
printf 'print("edit")\n' >> "$D/fx_engine/server.py"
mf_run "$D"
if [[ "$PF_RC" -eq 0 && "$(cat "$RUN_TMP/mf-outside.txt")" == "outside, keep" && -f "$D/$MF_REL" && ! -L "$D/$MF_REL" ]]; then
  pass "bootstrap: a symlink planted at engine-files.json.tmp is not written through"
else
  fail "bootstrap: planted tmp symlink rc=$PF_RC or the outside file changed"
fi
D="$RUN_TMP/mf-tmplink2"; mf_install "$D"
ln -s "$RUN_TMP/mf-outside.txt" "$D/.autonomous-team/engine-files.json.tmp"
printf 'print("edit")\n' >> "$D/fx_engine/db.py"
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && "$(cat "$RUN_TMP/mf-outside.txt")" == "outside, keep" && -f "$D/$MF_REL" && ! -L "$D/$MF_REL" ]]; then
  pass "uninstall: a symlink planted at engine-files.json.tmp is not written through"
else
  fail "uninstall: planted tmp symlink rc=$PF_RC or the outside file changed"
fi

# 7c. Two updates in a row keep both backups.
D="$RUN_TMP/mf-twice"; mf_install "$D"
printf 'print("first edit")\n' >> "$D/fx_engine/server.py"; mf_run "$D"
printf 'print("second edit")\n' >> "$D/fx_engine/server.py"; mf_run "$D"
B1="$(grep -l "first edit" "$D"/.autonomous-team/adopted-originals/*/fx_engine/server.py 2>/dev/null | wc -l)"
B2="$(grep -l "second edit" "$D"/.autonomous-team/adopted-originals/*/fx_engine/server.py 2>/dev/null | wc -l)"
if [[ "$B1" -eq 1 && "$B2" -eq 1 ]]; then
  pass "update: two updates keep both backups (each run has its own directory)"
else
  fail "update: backups collided (first=$B1 second=$B2)"
fi

# 7d. A symlinked parent directory is refused; the same file under a real directory is removed.
D="$RUN_TMP/mf-parent"
rm -rf "$D"; mkdir -p "$D/scripts/real" "$D/.autonomous-team"; git -C "$D" init -q
cp "$REPO_ROOT/scripts/update-apply.sh" "$D/scripts/real/x.sh"
ln -s real "$D/scripts/link"
python3 - "$D" "$REPO_ROOT" <<'MF_PARENT_PY'
import hashlib, json, sys
d, eng = sys.argv[1:3]
h = hashlib.sha256(open(d + "/scripts/real/x.sh", "rb").read()).hexdigest()
ent = lambda p: {"path": p, "sha256": h, "source": "scripts/update-apply.sh", "source_sha256": h}
json.dump({"schema": 1, "engine_commit": "x", "files": [ent("scripts/link/x.sh")]}, open(d + "/.autonomous-team/engine-files.json", "w"))
MF_PARENT_PY
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && -f "$D/scripts/real/x.sh" ]] && grep -q "kept (not removable.*: scripts/link/x.sh" "$RUN_TMP/mf-un.out"; then
  pass "uninstall: an entry reached through a symlinked parent directory is refused"
else
  fail "uninstall: symlinked parent rc=$PF_RC or the real file was removed"
fi
sed -i 's#scripts/link/x.sh#scripts/real/x.sh#' "$D/.autonomous-team/engine-files.json"
PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/mf-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && ! -e "$D/scripts/real/x.sh" ]]; then
  pass "uninstall: the same entry under a real directory is removed (the engine verifies it)"
else
  fail "uninstall: control entry rc=$PF_RC, file still there"
fi

# --- Root-file rules (safe-installer A3) ---
echo ""
echo "--- Root files: marked sections, .mcp.json merge, requirements sidecar, settings layout ---"

RF_HELPER="$REPO_ROOT/loop-bootstrap/root_files.py"
RF_TLS='<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->'
RF_TLE='<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->'
rf_block() { printf '%s\nengine text %s\n%s\n' "$RF_TLS" "$1" "$RF_TLE" > "$RUN_TMP/rf-block"; }
rf_apply() { python3 "$RF_HELPER" block-apply "$1" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-block"; }

# Marker replace keeps the text outside, in both directions, and is idempotent.
RF_F="$RUN_TMP/rf-claude.md"
printf 'my intro\n\nmy rules\n' > "$RF_F"
rf_block v1; rf_apply "$RF_F" > /dev/null
printf '\nmy outro, written after the install\n' >> "$RF_F"
rf_block v2; RF_OUT="$(rf_apply "$RF_F")"
if [[ "$RF_OUT" == replaced ]] \
   && grep -q 'engine text v2' "$RF_F" && ! grep -q 'engine text v1' "$RF_F" \
   && [[ "$(head -3 "$RF_F")" == $'my intro\n\nmy rules' ]] \
   && [[ "$(tail -1 "$RF_F")" == 'my outro, written after the install' ]]; then
  pass "root files: update replaces only the marked section; text before and after is kept"
else
  fail "root files: marker replace lost or kept the wrong text (out=$RF_OUT)"
fi
RF_BEFORE="$(sha256sum < "$RF_F")"
RF_OUT="$(rf_apply "$RF_F")"
if [[ "$RF_OUT" == unchanged && "$(sha256sum < "$RF_F")" == "$RF_BEFORE" ]]; then
  pass "root files: applying the same section twice leaves the file byte-identical"
else
  fail "root files: marker replace is not idempotent (out=$RF_OUT)"
fi
# Stripping start..end (what an uninstall does) leaves the user's text.
python3 -c '
import sys
t = open(sys.argv[1]).read().splitlines(keepends=True)
s = [i for i, l in enumerate(t) if l.strip() == sys.argv[2]][0]
e = [i for i, l in enumerate(t) if l.strip() == sys.argv[3]][0]
open(sys.argv[1], "w").write("".join(t[:s] + t[e + 1:]))
' "$RF_F" "$RF_TLS" "$RF_TLE"
if grep -q 'my intro' "$RF_F" && grep -q 'my outro' "$RF_F" && ! grep -q 'engine text' "$RF_F"; then
  pass "root files: stripping from the start marker to the end marker leaves only the user's text"
else
  fail "root files: stripping the section did not leave the user's text"
fi
# No trailing newline, and no file at all.
printf 'no newline at end' > "$RF_F"; rf_block v1; rf_apply "$RF_F" > /dev/null
if [[ "$(head -1 "$RF_F")" == 'no newline at end' ]] && grep -qxF "$RF_TLS" "$RF_F"; then
  pass "root files: a file with no final newline gets the section on its own lines"
else
  fail "root files: append onto a file with no final newline is wrong"
fi
rm -f "$RF_F"; rf_block v1; RF_OUT="$(rf_apply "$RF_F")"
if [[ "$RF_OUT" == created && -f "$RF_F" ]]; then pass "root files: missing file is created with the section"; else fail "root files: missing file was not created"; fi

# Malformed or duplicate markers fail closed: exit 4, file untouched.
rf_refuses() { # <label> <content>
  printf '%b' "$2" > "$RUN_TMP/rf-bad"
  local before rc=0 rc2=0; before="$(sha256sum < "$RUN_TMP/rf-bad")"
  rf_block v9
  rf_apply "$RUN_TMP/rf-bad" > /dev/null 2>&1 || rc=$?
  python3 "$RF_HELPER" block-check "$RUN_TMP/rf-bad" "$RF_TLS" "$RF_TLE" > /dev/null 2>&1 || rc2=$?
  if [[ $rc -eq 4 && $rc2 -eq 4 && "$(sha256sum < "$RUN_TMP/rf-bad")" == "$before" ]]; then
    pass "root files: $1 -> refused (exit 4), file untouched"
  else
    fail "root files: $1 -> rc=$rc check=$rc2 or file changed"
  fi
}
rf_refuses "start marker with no end marker" "mine\n$RF_TLS\nbody\n"
rf_refuses "end marker with no start marker" "mine\nbody\n$RF_TLE\n"
rf_refuses "duplicate pair" "$RF_TLS\na\n$RF_TLE\nmid\n$RF_TLS\nb\n$RF_TLE\n"
rf_refuses "two start markers, one end" "$RF_TLS\na\n$RF_TLS\nb\n$RF_TLE\n"
rf_refuses "end marker before start marker" "$RF_TLE\na\n$RF_TLS\n"
printf 'docs: look for %s in this file\n' "$RF_TLS" > "$RUN_TMP/rf-prose"
if python3 "$RF_HELPER" block-check "$RUN_TMP/rf-prose" "$RF_TLS" "$RF_TLE" 2>/dev/null; then
  pass "root files: a marker mentioned inside a sentence is not a marker"
else
  fail "root files: prose mentioning the marker was treated as a marker"
fi

# .mcp.json: merge keeps the user's servers; invalid JSON is refused.
printf '{"mcpServers": {"fx-demo": {"command": "fx-demo"}, "mine": {"command": "template-version"}}}\n' > "$RUN_TMP/rf-tpl.json"
printf '{\n    "mcpServers": {\n        "mine": {"command": "mine"},\n        "other": {"command": "other"}\n    },\n    "extra": 1\n}\n' > "$RUN_TMP/rf-mcp.json"
RF_OUT="$(python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-mcp.json" "$RUN_TMP/rf-tpl.json")"
if [[ "$RF_OUT" == merged ]] && python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
s = d["mcpServers"]
ok = list(s) == ["mine", "other", "fx-demo"] and s["mine"]["command"] == "mine" and d["extra"] == 1
raw = open(sys.argv[1]).read()
sys.exit(0 if ok and "\n    \"mcpServers\"" in raw else 1)
' "$RUN_TMP/rf-mcp.json"; then
  pass "mcp merge: user servers and values kept, engine server added, 4-space layout kept"
else
  fail "mcp merge: user servers lost or changed (out=$RF_OUT)"
fi
RF_BEFORE="$(sha256sum < "$RUN_TMP/rf-mcp.json")"
RF_OUT="$(python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-mcp.json" "$RUN_TMP/rf-tpl.json")"
if [[ "$RF_OUT" == unchanged && "$(sha256sum < "$RUN_TMP/rf-mcp.json")" == "$RF_BEFORE" ]]; then
  pass "mcp merge: second merge changes nothing"
else
  fail "mcp merge: not idempotent (out=$RF_OUT)"
fi
printf '{ "mcpServers": { "a": ' > "$RUN_TMP/rf-badmcp.json"
RF_BEFORE="$(sha256sum < "$RUN_TMP/rf-badmcp.json")"; RF_RC=0
python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-badmcp.json" "$RUN_TMP/rf-tpl.json" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 && "$(sha256sum < "$RUN_TMP/rf-badmcp.json")" == "$RF_BEFORE" ]]; then
  pass "mcp merge: invalid user JSON is refused (exit 4) and left untouched"
else
  fail "mcp merge: invalid JSON rc=$RF_RC or file changed"
fi
printf '[1, 2]\n' > "$RUN_TMP/rf-badmcp2.json"; RF_RC=0
python3 "$RF_HELPER" mcp-check "$RUN_TMP/rf-badmcp2.json" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 ]]; then pass "mcp merge: a non-object top level is refused"; else fail "mcp merge: non-object accepted"; fi

# .mcp.json from engine 0.0.2: JSON with full-line // comments (bug 52).
printf '{"mcpServers": {}}\n' > "$RUN_TMP/rf-empty-tpl.json"
RF_OLD="$REPO_ROOT/tests/fixtures/mcp/mcp-0.0.2.jsonc"
cp "$RF_OLD" "$RUN_TMP/rf-old.json"; rm -rf "$RUN_TMP/rf-bk"
RF_RC=0; python3 "$RF_HELPER" mcp-check "$RUN_TMP/rf-old.json" > /dev/null 2>&1 || RF_RC=$?
RF_ERR="$(FX_BACKUP_DIR="$RUN_TMP/rf-bk" python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-old.json" "$RUN_TMP/rf-empty-tpl.json" 2>&1 >"$RUN_TMP/rf-old.out")"
if [[ $RF_RC -eq 0 ]] && python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if d == {"mcpServers": {}} else 1)
' "$RUN_TMP/rf-old.json" && cmp -s "$RF_OLD" "$RUN_TMP/rf-bk/rf-old.json" && grep -q "comments removed" <<< "$RF_ERR"; then
  pass "mcp merge: the 0.0.2 commented template is accepted, rewritten as valid JSON, original saved, notice printed"
else
  fail "mcp merge: 0.0.2 template (check rc=$RF_RC, err=$RF_ERR)"
fi
cp "$RF_OLD" "$RUN_TMP/rf-old2.json"
python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-old2.json" "$RUN_TMP/rf-empty-tpl.json" > /dev/null 2>&1
if cmp -s "$RF_OLD" "$RUN_TMP/rf-old2.json.bak" && [[ "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])))' "$RUN_TMP/rf-old2.json")" == "{'mcpServers': {}}" ]]; then
  pass "mcp merge: without a backup dir the original is kept as a .bak sibling"
else
  fail "mcp merge: .bak sibling missing"
fi
printf '{\n  "mcpServers": {\n    // my note\n    "mine": {"command": "mine", "args": ["--url", "http://x//y"]},\n    "note": {"command": "// not a comment"}\n  }\n}\n' > "$RUN_TMP/rf-jsonc.json"
FX_BACKUP_DIR="$RUN_TMP/rf-bk2" python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-jsonc.json" "$RUN_TMP/rf-empty-tpl.json" > /dev/null 2>&1
if python3 -c '
import json, sys
s = json.load(open(sys.argv[1]))["mcpServers"]
sys.exit(0 if s["mine"] == {"command": "mine", "args": ["--url", "http://x//y"]} and s["note"]["command"] == "// not a comment" else 1)
' "$RUN_TMP/rf-jsonc.json"; then
  pass "mcp merge: a real server is kept and // inside string values is untouched"
else
  fail "mcp merge: JSONC server lost or string mangled"
fi
printf '{\n  "mcpServers": {\n    // note\n    "a": {"command": "a"}\n' > "$RUN_TMP/rf-jsonc-bad.json"
RF_BEFORE="$(sha256sum < "$RUN_TMP/rf-jsonc-bad.json")"; RF_RC=0
FX_BACKUP_DIR="$RUN_TMP/rf-bk3" python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-jsonc-bad.json" "$RUN_TMP/rf-empty-tpl.json" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 && "$(sha256sum < "$RUN_TMP/rf-jsonc-bad.json")" == "$RF_BEFORE" && ! -e "$RUN_TMP/rf-bk3" ]]; then
  pass "mcp merge: a broken commented file is still refused and nothing is written"
else
  fail "mcp merge: broken JSONC rc=$RF_RC or written"
fi
# Bug 52 backup path: never follow or overwrite a link (nor any existing file).
# Each case: exit 4, victim untouched, nothing written outside, .mcp.json unchanged.
rf_b52_new() {  # fresh target dir with a commented .mcp.json, and a victim outside it
  rm -rf "$RUN_TMP/b52f-t" "$RUN_TMP/b52f-out"; mkdir -p "$RUN_TMP/b52f-t" "$RUN_TMP/b52f-out"
  cp "$RF_OLD" "$RUN_TMP/b52f-t/.mcp.json"
  printf 'VICTIM' > "$RUN_TMP/b52f-out/victim"
  RF_B52_MCP="$(sha256sum < "$RUN_TMP/b52f-t/.mcp.json")"
  RF_RC=0
}
rf_b52_run() {  # optional FX_BACKUP_DIR as $1
  if [[ -n "${1:-}" ]]; then
    FX_TARGET_ROOT="$RUN_TMP/b52f-t" FX_BACKUP_DIR="$1" python3 "$RF_HELPER" mcp-merge "$RUN_TMP/b52f-t/.mcp.json" "$RUN_TMP/rf-empty-tpl.json" > /dev/null 2>&1 || RF_RC=$?
  else
    FX_TARGET_ROOT="$RUN_TMP/b52f-t" python3 "$RF_HELPER" mcp-merge "$RUN_TMP/b52f-t/.mcp.json" "$RUN_TMP/rf-empty-tpl.json" > /dev/null 2>&1 || RF_RC=$?
  fi
}
rf_b52_check() {  # name
  if [[ $RF_RC -eq 4 && "$(sha256sum < "$RUN_TMP/b52f-t/.mcp.json")" == "$RF_B52_MCP" \
        && "$(cat "$RUN_TMP/b52f-out/victim")" == "VICTIM" \
        && "$(ls -A "$RUN_TMP/b52f-out")" == "victim" ]]; then
    pass "mcp merge backup: $1 is refused (exit 4), victim and .mcp.json untouched, nothing written"
  else
    fail "mcp merge backup: $1 rc=$RF_RC or the victim/.mcp.json changed or a file was written"
  fi
}
rf_b52_new; ln -s "$RUN_TMP/b52f-out/victim" "$RUN_TMP/b52f-t/.mcp.json.bak"
rf_b52_run; rf_b52_check "a .mcp.json.bak symlink"
rf_b52_new; ln -s "$RUN_TMP/b52f-out/victim" "$RUN_TMP/b52f-t/.mcp.json.bak"
rf_b52_run "$RUN_TMP/b52f-t/bk"
if [[ $RF_RC -eq 0 ]] && [[ "$(cat "$RUN_TMP/b52f-out/victim")" == "VICTIM" ]]; then
  pass "mcp merge backup: with a backup dir the .bak symlink is not involved"
else
  fail "mcp merge backup: backup dir case rc=$RF_RC"
fi
rf_b52_new; printf 'OLD-BAK' > "$RUN_TMP/b52f-t/.mcp.json.bak"
rf_b52_run
if [[ $RF_RC -eq 4 && "$(sha256sum < "$RUN_TMP/b52f-t/.mcp.json")" == "$RF_B52_MCP" && "$(cat "$RUN_TMP/b52f-t/.mcp.json.bak")" == "OLD-BAK" ]]; then
  pass "mcp merge backup: an existing regular .mcp.json.bak is refused, not overwritten"
else
  fail "mcp merge backup: existing .bak rc=$RF_RC"
fi
rf_b52_new; ln -s "$RUN_TMP/b52f-out" "$RUN_TMP/b52f-t/.autonomous-team"
rf_b52_run "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals/run1"; rf_b52_check "a symlinked .autonomous-team"
rf_b52_new; mkdir -p "$RUN_TMP/b52f-t/.autonomous-team"; ln -s "$RUN_TMP/b52f-out" "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals"
rf_b52_run "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals/run1"; rf_b52_check "a symlinked adopted-originals"
rf_b52_new; mkdir -p "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals"; ln -s "$RUN_TMP/b52f-out" "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals/run1"
rf_b52_run "$RUN_TMP/b52f-t/.autonomous-team/adopted-originals/run1"; rf_b52_check "a symlinked run dir"
rf_b52_new; mkdir -p "$RUN_TMP/b52f-t/bk"; printf 'OLD' > "$RUN_TMP/b52f-t/bk/.mcp.json"
rf_b52_run "$RUN_TMP/b52f-t/bk"
if [[ $RF_RC -eq 4 && "$(sha256sum < "$RUN_TMP/b52f-t/.mcp.json")" == "$RF_B52_MCP" && "$(cat "$RUN_TMP/b52f-t/bk/.mcp.json")" == "OLD" ]]; then
  pass "mcp merge backup: an existing saved original in the backup dir is not overwritten"
else
  fail "mcp merge backup: existing backup file rc=$RF_RC"
fi
printf '{"mcpServers": {"a": {"command": "a",},}}\n' > "$RUN_TMP/rf-trail.json"; RF_RC=0
python3 "$RF_HELPER" mcp-check "$RUN_TMP/rf-trail.json" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 ]]; then pass "mcp check: trailing commas are still refused"; else fail "mcp check: trailing comma accepted"; fi
printf '{"mcpServers": {}}\n' > "$RUN_TMP/rf-empty-tpl.json"; rm -f "$RUN_TMP/rf-new.json"
RF_OUT="$(python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-new.json" "$RUN_TMP/rf-empty-tpl.json")"
if [[ "$RF_OUT" == none && ! -e "$RUN_TMP/rf-new.json" ]]; then
  pass "mcp merge: a template with no servers writes no file"
else
  fail "mcp merge: wrote a file for an empty template"
fi
if python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert not d['mcpServers']" "$REPO_ROOT/loop-bootstrap/templates/.mcp.json.template"; then
  pass "mcp merge: the shipped template is valid JSON"
else
  fail "mcp merge: the shipped template is not valid JSON"
fi

# Backup folder under a link: --adopt over a clash is refused up front (exit 4),
# nothing written outside the target, the target's files unchanged.
b52f_adopt_case() {  # name, setup (function name)
  local name="$1" setup="$2" t="$RUN_TMP/b52f-adopt" out="$RUN_TMP/b52f-adopt-out"
  pf_make_fixture "$t"; rm -rf "$out"; mkdir -p "$out"; printf 'VICTIM' > "$out/victim"
  "$setup" "$t" "$out"
  local before out_before rc=0
  before="$(pf_tree_hash "$t")"; out_before="$(pf_tree_hash "$out")"
  bash "$BOOTSTRAP" --repo acme/b52f --adopt "$t" > "$RUN_TMP/b52f-adopt.log" 2>&1 || rc=$?
  if [[ $rc -eq 4 && "$(pf_tree_hash "$t")" == "$before" && "$(pf_tree_hash "$out")" == "$out_before" \
        && "$(ls -A "$out")" == "victim" ]] && grep -q "Refusing to install" "$RUN_TMP/b52f-adopt.log"; then
    pass "adopt backup: $name is refused (exit 4), nothing written, target and outside folder unchanged"
  else
    fail "adopt backup: $name rc=$rc (see $RUN_TMP/b52f-adopt.log)"
  fi
}
b52f_setup_at() { ln -s "$2" "$1/.autonomous-team"; }
b52f_setup_ao() { mkdir -p "$1/.autonomous-team"; ln -s "$2" "$1/.autonomous-team/adopted-originals"; }
b52f_adopt_case "a symlinked .autonomous-team" b52f_setup_at
b52f_adopt_case "a symlinked adopted-originals" b52f_setup_ao

# Full install into a repo that already has every root file.
RF_T="$RUN_TMP/rf-install"; rm -rf "$RF_T"; mkdir -p "$RF_T/.claude"
git -C "$RF_T" init -q
printf '# Mine\n\nbuild: make\n' > "$RF_T/CLAUDE.md"
printf 'dist/\n.env\n' > "$RF_T/.gitignore"
printf 'flask==3.0\n' > "$RF_T/requirements.txt"
printf '{\n    "zeta": 1,\n    "permissions": {"allow": ["Bash(ls)"]},\n    "alpha": {"b": 2, "a": 1}\n}' > "$RF_T/.claude/settings.json"
printf '{"mcpServers": {"mine": {"command": "mine"}}}\n' > "$RF_T/.mcp.json"
RF_MCP_BEFORE="$(sha256sum < "$RF_T/.mcp.json")"
RF_RC=0
bash "$BOOTSTRAP" --repo acme/rf-install "$RF_T" > "$RUN_TMP/rf-install.out" 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 0 ]]; then pass "root files: install into a repo with every root file exits 0"; else fail "root files: install rc=$RF_RC (see $RUN_TMP/rf-install.out)"; fi

if [[ "$(head -3 "$RF_T/CLAUDE.md")" == $'# Mine\n\nbuild: make' ]] && grep -qxF "$RF_TLS" "$RF_T/CLAUDE.md" && grep -qxF "$RF_TLE" "$RF_T/CLAUDE.md"; then
  pass "CLAUDE.md: user text first, engine section between markers"
else
  fail "CLAUDE.md: user text or markers wrong after install"
fi
if [[ "$(head -2 "$RF_T/.gitignore")" == $'dist/\n.env' ]] && grep -qxF '# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<' "$RF_T/.gitignore"; then
  pass ".gitignore: user rules first, managed block with both markers"
else
  fail ".gitignore: user rules or markers wrong after install"
fi
if [[ "$(cat "$RF_T/requirements.txt")" == "flask==3.0" ]] && grep -q duckdb "$RF_T/requirements-fulcrumaxe.txt"; then
  pass "requirements: the user's requirements.txt is untouched and the engine list is in the sidecar"
else
  fail "requirements: user file changed or sidecar missing"
fi
if [[ "$(sha256sum < "$RF_T/.mcp.json")" == "$RF_MCP_BEFORE" ]]; then
  pass ".mcp.json: user file untouched when the engine has no server to add"
else
  fail ".mcp.json: user file was rewritten"
fi
if python3 -c '
import json, sys
raw = open(sys.argv[1]).read()
d = json.loads(raw)
ok = list(d)[:3] == ["zeta", "permissions", "alpha"] and list(d["alpha"]) == ["b", "a"]
ok = ok and d["permissions"]["allow"] == ["Bash(ls)"] and "hooks" in d
ok = ok and raw.startswith("{\n    \"zeta\": 1,\n    \"permissions\"") and not raw.endswith("\n")
sys.exit(0 if ok else 1)
' "$RF_T/.claude/settings.json"; then
  pass "settings.json: key order, 4-space indent and no-final-newline kept; hooks added"
else
  fail "settings.json: user layout or keys changed (see $RF_T/.claude/settings.json)"
fi

# Update, both directions: engine text changes inside the markers, user text outside.
python3 -c '
import sys
c = open(sys.argv[1]).read().replace("Team Lead", "OLD ENGINE WORDS", 1)
open(sys.argv[1], "w").write("user line above\n" + c + "user line below\n")
g = open(sys.argv[2]).read().replace(".autonomous-team/loop.log", "OLD-ENGINE-RULE", 1)
open(sys.argv[2], "w").write("# my top rule\n" + g + "my-bottom-rule/\n")
' "$RF_T/CLAUDE.md" "$RF_T/.gitignore"
RF_RC=0
bash "$BOOTSTRAP" --repo acme/rf-install "$RF_T" > "$RUN_TMP/rf-update.out" 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 0 ]] && ! grep -q 'OLD ENGINE WORDS' "$RF_T/CLAUDE.md" && ! grep -q 'OLD-ENGINE-RULE' "$RF_T/.gitignore" \
   && grep -qx 'user line above' "$RF_T/CLAUDE.md" && [[ "$(tail -1 "$RF_T/CLAUDE.md")" == 'user line below' ]] \
   && [[ "$(head -1 "$RF_T/.gitignore")" == '# my top rule' ]] && [[ "$(tail -1 "$RF_T/.gitignore")" == 'my-bottom-rule/' ]] \
   && grep -qx '.autonomous-team/loop.log' "$RF_T/.gitignore"; then
  pass "update: engine sections are refreshed from the engine, user text above and below survives"
else
  fail "update: section refresh or user text wrong (rc=$RF_RC, see $RUN_TMP/rf-update.out)"
fi
rf_snap() { (cd "$RF_T" && sha256sum CLAUDE.md .gitignore .mcp.json requirements.txt requirements-fulcrumaxe.txt .claude/settings.json); }
RF_SNAP="$(rf_snap)"
bash "$BOOTSTRAP" --repo acme/rf-install "$RF_T" > "$RUN_TMP/rf-update2.out" 2>&1 || true
if [[ "$RF_SNAP" == "$(rf_snap)" ]]; then
  pass "root files: a further run leaves all six root files byte-identical"
else
  fail "root files: a further run changed a root file"
fi

# A refusal happens before anything is written.
rf_bootstrap_refused() { # <label> <file> <content>
  local d="$RUN_TMP/rf-refuse"; rm -rf "$d"; mkdir -p "$d"; git -C "$d" init -q
  printf '%b' "$3" > "$d/$2"
  local before rc=0; before="$(pf_tree_hash "$d")"
  bash "$BOOTSTRAP" --repo acme/rf-refuse "$d" > "$RUN_TMP/rf-refuse.out" 2>&1 || rc=$?
  if [[ $rc -eq 4 && "$(pf_tree_hash "$d")" == "$before" ]]; then
    pass "bootstrap: $1 -> exit 4, nothing written"
  else
    fail "bootstrap: $1 -> rc=$rc or tree changed (see $RUN_TMP/rf-refuse.out)"
  fi
}
rf_bootstrap_refused "CLAUDE.md with a start marker and no end marker" CLAUDE.md "mine\n$RF_TLS\nbody\n"
rf_bootstrap_refused ".gitignore with a duplicated managed block" .gitignore "# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>\n# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<\n# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>\n# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<\n"
rf_bootstrap_refused "invalid .mcp.json" .mcp.json '{ "mcpServers": '

# --- Root files: never write through a link, keep the mode, refuse odd input ---
# A planted temp name is never opened: the helper picks its own unique name.
RF_P="$RUN_TMP/rf-plant"; rm -rf "$RF_P"; mkdir -p "$RF_P"
printf 'outside file, must not change\n' > "$RUN_TMP/rf-outside"
printf 'mine\n' > "$RF_P/CLAUDE.md"
ln -s "$RUN_TMP/rf-outside" "$RF_P/CLAUDE.md.fx-tmp"
ln -s "$RUN_TMP/rf-outside" "$RF_P/.fx-tmp"
rf_block v1; RF_RC=0
python3 "$RF_HELPER" block-apply "$RF_P/CLAUDE.md" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-block" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 0 && "$(cat "$RUN_TMP/rf-outside")" == 'outside file, must not change' ]] \
   && grep -q 'engine text v1' "$RF_P/CLAUDE.md" && [[ -z "$(ls -A "$RF_P" | grep -v -e '^CLAUDE.md' -e '^.fx-tmp$')" ]]; then
  pass "write safety: links planted at guessable temp names are not followed, no temp file left behind"
else
  fail "write safety: planted temp-name link was followed or a temp file was left (rc=$RF_RC)"
fi

# A symlinked target is refused by the helper, and by a whole install, before any write.
rf_link_refused() { # <label> <relative path to plant as a link> <kind: file|dir>
  local d="$RUN_TMP/rf-link"; rm -rf "$d" "$RUN_TMP/rf-link-out"; mkdir -p "$d"; git -C "$d" init -q
  printf 'outside file, must not change\n' > "$RUN_TMP/rf-link-out"
  mkdir -p "$d/$(dirname "$2")"
  if [[ "$3" == dir ]]; then
    mkdir -p "$RUN_TMP/rf-link-outdir"; rm -rf "$RUN_TMP/rf-link-outdir"/*; ln -s "$RUN_TMP/rf-link-outdir" "$d/$2"
  else
    ln -s "$RUN_TMP/rf-link-out" "$d/$2"
  fi
  local rc=0
  bash "$BOOTSTRAP" --repo acme/rf-link "$d" > "$RUN_TMP/rf-link.out" 2>&1 || rc=$?
  if [[ $rc -eq 4 && "$(cat "$RUN_TMP/rf-link-out")" == 'outside file, must not change' ]] \
     && [[ -z "$(ls -A "$RUN_TMP/rf-link-outdir" 2>/dev/null)" ]] && [[ ! -d "$d/fx_engine" ]]; then
    pass "write safety: $1 -> exit 4, nothing written through the link, nothing else installed"
  else
    fail "write safety: $1 -> rc=$rc or the link target changed (see $RUN_TMP/rf-link.out)"
  fi
}
rf_link_refused "symlinked CLAUDE.md" CLAUDE.md file
rf_link_refused "symlinked .gitignore" .gitignore file
rf_link_refused "symlinked .mcp.json" .mcp.json file
rf_link_refused "symlinked .claude/settings.json" .claude/settings.json file
rf_link_refused "dangling-or-live requirements-fulcrumaxe.txt link" requirements-fulcrumaxe.txt file
rf_link_refused "symlinked .claude directory" .claude dir

# The sidecar is only ever written when requirements.txt exists; a planted link there must also be refused on its own.
RF_S="$RUN_TMP/rf-sidecar"; rm -rf "$RF_S"; mkdir -p "$RF_S"; git -C "$RF_S" init -q
printf 'flask==3.0\n' > "$RF_S/requirements.txt"
printf 'outside file, must not change\n' > "$RUN_TMP/rf-sidecar-out"
ln -s "$RUN_TMP/rf-sidecar-out" "$RF_S/requirements-fulcrumaxe.txt"
RF_RC=0; bash "$BOOTSTRAP" --repo acme/rf-sidecar "$RF_S" > "$RUN_TMP/rf-sidecar.out" 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 && "$(cat "$RUN_TMP/rf-sidecar-out")" == 'outside file, must not change' && "$(cat "$RF_S/requirements.txt")" == 'flask==3.0' ]]; then
  pass "write safety: a planted requirements-fulcrumaxe.txt link is refused, user requirements.txt untouched"
else
  fail "write safety: sidecar link rc=$RF_RC or the link target changed"
fi
RF_RC=0; python3 "$RF_HELPER" copy "$REPO_ROOT/loop-bootstrap/templates/requirements.txt.template" "$RF_S/requirements-fulcrumaxe.txt" > /dev/null 2>&1 || RF_RC=$?
if [[ $RF_RC -eq 4 && "$(cat "$RUN_TMP/rf-sidecar-out")" == 'outside file, must not change' ]]; then
  pass "write safety: the copy helper itself refuses a link at the destination"
else
  fail "write safety: the copy helper wrote through a link (rc=$RF_RC)"
fi

# The file's mode is kept (a 0444 file stays 0444), for sections and for JSON.
printf 'locked\n' > "$RUN_TMP/rf-mode.md"; chmod 444 "$RUN_TMP/rf-mode.md"
rf_block v1; python3 "$RF_HELPER" block-apply "$RUN_TMP/rf-mode.md" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-block" > /dev/null 2>&1 || true
printf '{"mcpServers": {}}\n' > "$RUN_TMP/rf-mode.json"; chmod 640 "$RUN_TMP/rf-mode.json"
python3 "$RF_HELPER" mcp-merge "$RUN_TMP/rf-mode.json" "$RUN_TMP/rf-tpl.json" > /dev/null 2>&1 || true
if [[ "$(stat -c %a "$RUN_TMP/rf-mode.md")" == 444 ]] && grep -q 'engine text v1' "$RUN_TMP/rf-mode.md" \
   && [[ "$(stat -c %a "$RUN_TMP/rf-mode.json")" == 640 ]] && grep -q 'fx-demo' "$RUN_TMP/rf-mode.json"; then
  pass "write safety: original file modes (0444, 0640) are kept across a write"
else
  fail "write safety: file mode changed (md=$(stat -c %a "$RUN_TMP/rf-mode.md") json=$(stat -c %a "$RUN_TMP/rf-mode.json"))"
fi
chmod 644 "$RUN_TMP/rf-mode.md"

# Deep JSON is a refusal, not a crash with a traceback.
python3 -c 'import sys; sys.stdout.write("[" * 200000)' > "$RUN_TMP/rf-deep.json"
RF_RC=0; RF_ERR="$(python3 "$RF_HELPER" mcp-check "$RUN_TMP/rf-deep.json" 2>&1 >/dev/null)" || RF_RC=$?
if [[ $RF_RC -eq 4 && "$RF_ERR" != *Traceback* ]]; then
  pass "mcp merge: JSON nested far too deep is refused (exit 4), no traceback"
else
  fail "mcp merge: deep JSON rc=$RF_RC err=${RF_ERR:0:80}"
fi
RF_RC=0; python3 "$RF_HELPER" json-check "$RUN_TMP/rf-deep.json" > /dev/null 2>&1 || RF_RC=$?
[[ $RF_RC -eq 4 ]] && pass "settings check: deep JSON is refused (exit 4)" || fail "settings check: deep JSON rc=$RF_RC"

# A marker inside a fenced code block, or indented, is not a marker.
printf 'See:\n```\n%s\n%s\n```\n  %s\nmore\n' "$RF_TLS" "$RF_TLE" "$RF_TLS" > "$RUN_TMP/rf-fence"
RF_RC=0; python3 "$RF_HELPER" block-check "$RUN_TMP/rf-fence" "$RF_TLS" "$RF_TLE" > /dev/null 2>&1 || RF_RC=$?
rf_block v1; RF_OUT="$(python3 "$RF_HELPER" block-apply "$RUN_TMP/rf-fence" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-block")"
if [[ $RF_RC -eq 0 && "$RF_OUT" == appended ]] && [[ "$(head -5 "$RUN_TMP/rf-fence" | tail -1)" == '```' ]] \
   && [[ "$(grep -cxF "$RF_TLS" "$RUN_TMP/rf-fence")" == 2 ]]; then
  pass "root files: markers inside a fenced code block or indented are text; the section is appended after them"
else
  fail "root files: fenced or indented marker was treated as a real one (rc=$RF_RC out=$RF_OUT)"
fi

# An empty or markerless block source never removes or duplicates a section.
printf 'keep me\n' > "$RUN_TMP/rf-keep.md"; rf_block v1; python3 "$RF_HELPER" block-apply "$RUN_TMP/rf-keep.md" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-block" > /dev/null
RF_BEFORE="$(sha256sum < "$RUN_TMP/rf-keep.md")"
: > "$RUN_TMP/rf-empty-block"; printf 'text with no markers\n' > "$RUN_TMP/rf-nomark-block"
RF_RC=0; RF_RC2=0
python3 "$RF_HELPER" block-apply "$RUN_TMP/rf-keep.md" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-empty-block" > /dev/null 2>&1 || RF_RC=$?
python3 "$RF_HELPER" block-apply "$RUN_TMP/rf-keep.md" "$RF_TLS" "$RF_TLE" "$RUN_TMP/rf-nomark-block" > /dev/null 2>&1 || RF_RC2=$?
if [[ $RF_RC -eq 4 && $RF_RC2 -eq 4 && "$(sha256sum < "$RUN_TMP/rf-keep.md")" == "$RF_BEFORE" ]]; then
  pass "root files: an empty or markerless block source is refused and the file is left as it was"
else
  fail "root files: empty/markerless block source rc=$RF_RC/$RF_RC2 or file changed"
fi

# Fresh repo: no .mcp.json is invented, requirements.txt is the engine's.
RF_FRESH="$RUN_TMP/rf-fresh"; rm -rf "$RF_FRESH"; mkdir -p "$RF_FRESH"; git -C "$RF_FRESH" init -q
bash "$BOOTSTRAP" --repo acme/rf-fresh "$RF_FRESH" > "$RUN_TMP/rf-fresh.out" 2>&1 || true
if [[ ! -e "$RF_FRESH/.mcp.json" && -f "$RF_FRESH/requirements.txt" && ! -e "$RF_FRESH/requirements-fulcrumaxe.txt" ]]; then
  pass "fresh repo: no .mcp.json created, requirements.txt installed, no sidecar"
else
  fail "fresh repo: unexpected .mcp.json, missing requirements.txt or stray sidecar"
fi

# --- Stage-then-commit (A4) ---
# st_run <dir> [flags...]: runs bootstrap with a private TMPDIR so a leftover
# staging dir is visible. Sets ST_RC. ST_ENV may carry one VAR=value.
st_run() {
  local dir="$1"; shift
  ST_TMP="$RUN_TMP/st-tmp"; rm -rf "$ST_TMP"; mkdir -p "$ST_TMP"
  ST_RC=0
  env TMPDIR="$ST_TMP" ${ST_ENV:-ST_UNUSED=1} bash "${ST_BOOT:-$BOOTSTRAP}" --repo acme/st-stage "$@" "$dir" > "$RUN_TMP/st-run.out" 2>&1 || ST_RC=$?
}
# st_copy_sed <sed-expr>...: make a modified copy of the installer next to the
# real one (it finds its templates relative to itself) and point st_run at it.
# The shipped installer reads no test variables; faults are injected by editing
# a copy. Fails the test run if an expression changed nothing.
st_copy_sed() {
  local expr
  ST_BOOT="$REPO_ROOT/loop-bootstrap/.bootstrap-st-copy.$$.sh"
  cp "$BOOTSTRAP" "$ST_BOOT"
  for expr in "$@"; do
    sed -i.bak -e "$expr" "$ST_BOOT"; rm -f "$ST_BOOT.bak"
  done
  if cmp -s "$BOOTSTRAP" "$ST_BOOT"; then fail "stage: test copy of the installer is identical to the shipped one"; fi
}
st_copy_drop() { rm -f "$ST_BOOT"; ST_BOOT=""; }
# st_fail_commit_expr <N>: sed expression making the commit fail after N files.
st_fail_commit_expr() {
  printf '%s' 's|^    mv -f "\$tmp" "\$dst"$|    if [[ "\$n" -ge '"$1"' ]]; then echo "[test-only] failing the commit" >\&2; return 1; fi; mv -f "\$tmp" "\$dst"|'
}
st_leftovers() { find "$ST_TMP" -mindepth 1 | wc -l; }
st_make_fixture() { # files the install takes over (needs --adopt) and files it appends to
  pf_make_fixture "$1"
  printf 'node_modules/\n' > "$1/.gitignore"
  printf '# my project\n' > "$1/CLAUDE.md"
}

# A smoke-test failure leaves the target byte-for-byte untouched and removes the stage.
D="$RUN_TMP/st-smoke"; st_make_fixture "$D"
BEFORE="$(pf_tree_hash "$D")"
ST_ENV="" st_run "$D" --adopt --simulate-missing fx_engine/server.py
if [[ "$ST_RC" -ne 0 && "$(pf_tree_hash "$D")" == "$BEFORE" && "$(st_leftovers)" -eq 0 ]] \
   && grep -q "failed to import" "$RUN_TMP/st-run.out" && [[ ! -e "$D/.autonomous-team" ]]; then
  pass "stage: forced smoke failure leaves the target untouched and the stage removed"
else
  fail "stage: smoke failure rc=$ST_RC, tree changed, or stage left behind ($(st_leftovers) item(s) in TMPDIR)"
fi

# A copy that dies part-way through the commit rolls back: replaced files
# restored, new files and directories gone, no temp files left.
D="$RUN_TMP/st-interrupt"; st_make_fixture "$D"
BEFORE="$(pf_tree_hash "$D")"
st_copy_sed "$(st_fail_commit_expr 40)"
ST_ENV="" st_run "$D" --adopt
st_copy_drop
if [[ "$ST_RC" -ne 0 && "$(pf_tree_hash "$D")" == "$BEFORE" && "$(st_leftovers)" -eq 0 ]] \
   && grep -q "failing the commit" "$RUN_TMP/st-run.out" \
   && [[ -z "$(find "$D" -name '*.fx-new.*' -o -name '*.fx-undo.*')" ]] \
   && [[ ! -e "$D/hooks" && ! -e "$D/.autonomous-team" ]]; then
  pass "stage: a copy interrupted mid-commit is rolled back completely"
else
  fail "stage: interrupted commit rc=$ST_RC, tree changed, or debris left"
fi

# Success: files land in the target, the user's content survives, the stage
# is removed and its path appears in no installed file.
D="$RUN_TMP/st-ok"; st_make_fixture "$D"
ST_ENV="" st_run "$D" --adopt
if [[ "$ST_RC" -eq 0 && "$(st_leftovers)" -eq 0 ]] \
   && [[ -f "$D/.autonomous-team/engine-install.json" && -d "$D/scripts" ]] \
   && ! grep -rqF "fx-install-stage" "$D/.autonomous-team" "$D/.claude/settings.json" "$D/CLAUDE.md" 2>/dev/null \
   && grep -q "^# my project" "$D/CLAUDE.md" && grep -q "^node_modules/" "$D/.gitignore" \
   && [[ -n "$(find "$D/.autonomous-team/adopted-originals" -path "*/fx_engine/server.py" -type f 2>/dev/null)" ]]; then
  pass "stage: a successful install commits the files, keeps the user's content and removes the stage"
else
  fail "stage: success path rc=$ST_RC, stage left behind, or stage path leaked into a file"
fi

# The A1 clash preflight still runs first: a clash stops the install before
# any stage exists.
D="$RUN_TMP/st-preflight"; st_make_fixture "$D"
BEFORE="$(pf_tree_hash "$D")"
ST_ENV="" st_run "$D"
if [[ "$ST_RC" -eq 3 && "$(pf_tree_hash "$D")" == "$BEFORE" && "$(st_leftovers)" -eq 0 ]] \
   && grep -q "scripts/setup-dev.sh" "$RUN_TMP/st-run.out" && ! grep -q "staging the install" "$RUN_TMP/st-run.out"; then
  pass "stage: the clash preflight still refuses first (exit 3, no stage created)"
else
  fail "stage: preflight order rc=$ST_RC"
fi

# The shipped installer reads no FX_TEST_* variable: nothing in the environment
# can switch a safeguard off.
if ! grep -q 'FX_TEST_' "$BOOTSTRAP"; then
  pass "stage: the shipped bootstrap.sh reads no FX_TEST_* variables"
else
  fail "stage: bootstrap.sh still mentions an FX_TEST_ variable"
fi

# --dry-run stages nothing.
D="$RUN_TMP/st-dry"; st_make_fixture "$D"
BEFORE="$(pf_tree_hash "$D")"
ST_ENV="" st_run "$D" --adopt --dry-run
if [[ "$ST_RC" -eq 0 && "$(pf_tree_hash "$D")" == "$BEFORE" && "$(st_leftovers)" -eq 0 ]]; then
  pass "stage: --dry-run writes nothing and creates no stage"
else
  fail "stage: dry-run rc=$ST_RC or wrote something"
fi

# st_hash <dir>: like pf_tree_hash, but also covers permission bits and symlink
# targets, so a mode-only change or a re-pointed link is noticed.
st_hash() {
  (cd "$1" && find . -path ./.git -prune -o \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r f; do
    if [[ -L "$f" ]]; then
      printf '%s -> %s\n' "$f" "$(readlink "$f")"
    else
      printf '%s %s %s\n' "$f" "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")" "$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)"
    fi
  done | sha256sum | cut -d' ' -f1)
}

# The commit's temp names are exclusive: a symlink planted at every name the old
# pid-based scheme could have used must not be followed to the file outside.
D="$RUN_TMP/st-plant"; st_make_fixture "$D"
# Root-level files are rewritten by the commit and are not covered by the
# payload link scan, so the plant sits where only the temp-name defence helps.
printf 'outside original\n' > "$RUN_TMP/st-outside-file"
for ((_p = $$ - 200; _p < $$ + 4000; _p++)); do
  ln -s "$RUN_TMP/st-outside-file" "$D/CLAUDE.md.fx-new.$_p"
  ln -s "$RUN_TMP/st-outside-file" "$D/.gitignore.fx-new.$_p"
done
ST_ENV="" st_run "$D" --adopt
if [[ "$ST_RC" -eq 0 && "$(cat "$RUN_TMP/st-outside-file")" == "outside original" ]] \
   && grep -q "^# my project" "$D/CLAUDE.md" && [[ ! -L "$D/CLAUDE.md" ]]; then
  pass "stage: a symlink planted at a guessable temp name is not followed (outside file untouched)"
else
  fail "stage: planted temp-name link rc=$ST_RC or the outside file changed"
fi

# A payload directory that is a symlink is refused before any stage exists.
D="$RUN_TMP/st-linkdir"; st_make_fixture "$D"
rm -rf "$D/fx_engine"; mkdir -p "$RUN_TMP/st-outside-dir"; ln -s "$RUN_TMP/st-outside-dir" "$D/fx_engine"
BEFORE="$(st_hash "$D")"
ST_ENV="" st_run "$D" --adopt
if [[ "$ST_RC" -eq 3 && "$(st_hash "$D")" == "$BEFORE" && "$(st_leftovers)" -eq 0 && -z "$(ls -A "$RUN_TMP/st-outside-dir")" ]] \
   && grep -q "fx_engine" "$RUN_TMP/st-run.out" && ! grep -q "staging the install" "$RUN_TMP/st-run.out"; then
  pass "stage: a symlinked payload directory is refused before staging, nothing written outside"
else
  fail "stage: symlinked backend rc=$ST_RC or something was written"
fi

# A link inside a payload directory that leaves the repo is refused too.
D="$RUN_TMP/st-linkinner"; st_make_fixture "$D"
ln -s "$RUN_TMP/st-outside-dir" "$D/scripts/lib"
BEFORE="$(st_hash "$D")"
ST_ENV="" st_run "$D" --adopt
if [[ "$ST_RC" -eq 3 && "$(st_hash "$D")" == "$BEFORE" && -z "$(ls -A "$RUN_TMP/st-outside-dir")" ]] \
   && grep -q "scripts/lib" "$RUN_TMP/st-run.out"; then
  pass "stage: a link inside the payload that leaves the repo is refused"
else
  fail "stage: inner outside link rc=$ST_RC or something was written"
fi

# Stage exclusions: unreadable files in the excluded directories would break the
# copy if the exclusion were missing (skipped when running as root).
if [[ "$(id -u)" -ne 0 ]]; then
  D="$RUN_TMP/st-excl"; st_make_fixture "$D"
  for _x in node_modules sub/node_modules .venv dist build; do
    mkdir -p "$D/$_x"; printf 'x\n' > "$D/$_x/secret"; chmod 000 "$D/$_x/secret"
  done
  ST_ENV="" st_run "$D" --adopt
  if [[ "$ST_RC" -eq 0 && "$(st_leftovers)" -eq 0 && -f "$D/.autonomous-team/engine-install.json" ]]; then
    pass "stage: .git, node_modules (nested too), .venv, dist and build are not copied into the stage"
  else
    fail "stage: exclusions rc=$ST_RC"
  fi
  find "$D" -name secret -exec chmod 600 {} + 2>/dev/null || true
fi

# Unchanged files are skipped, and a mode-only change is committed.
D="$RUN_TMP/st-skip"; st_make_fixture "$D"
ST_ENV="" st_run "$D" --adopt
FIRST_RC="$ST_RC"
SKIP_FILE="$(cd "$D" && find scripts -maxdepth 1 -type f -perm 755 | LC_ALL=C sort | head -1)"
M1="$(stat -c %Y "$D/$SKIP_FILE" 2>/dev/null || stat -f %m "$D/$SKIP_FILE")"
chmod 750 "$D/$SKIP_FILE"
sleep 1
ST_ENV="" st_run "$D" --adopt
M2="$(stat -c %a "$D/$SKIP_FILE" 2>/dev/null || stat -f %Lp "$D/$SKIP_FILE")"
N2="$(sed -n 's/.*committed \([0-9]*\) file(s).*/\1/p' "$RUN_TMP/st-run.out")"
if [[ "$FIRST_RC" -eq 0 && "$ST_RC" -eq 0 && "$M2" == "755" && -n "$N2" && "$N2" -lt 20 ]]; then
  pass "stage: a second run commits only what changed (including a mode-only change: $N2 file(s))"
else
  fail "stage: skip/mode rc=$FIRST_RC/$ST_RC mode=$M2 committed=$N2"
fi
BEFORE="$(st_hash "$D")"
st_copy_sed "$(st_fail_commit_expr 0)"
ST_ENV="" st_run "$D" --adopt
st_copy_drop
if [[ "$(st_hash "$D")" == "$BEFORE" ]]; then
  pass "stage: a failed commit leaves modes and link targets as they were"
else
  fail "stage: failed commit changed modes or links"
fi

# TMPDIR inside the target is refused.
D="$RUN_TMP/st-tmpin"; st_make_fixture "$D"; mkdir -p "$D/tmpdir"
BEFORE="$(st_hash "$D")"
ST_RC=0
TMPDIR="$D/tmpdir" bash "$BOOTSTRAP" --repo acme/st-stage --adopt "$D" > "$RUN_TMP/st-run.out" 2>&1 || ST_RC=$?
if [[ "$ST_RC" -ne 0 && "$(st_hash "$D")" == "$BEFORE" ]] && grep -q "TMPDIR" "$RUN_TMP/st-run.out"; then
  pass "stage: TMPDIR inside the target is refused"
else
  fail "stage: TMPDIR inside target rc=$ST_RC"
fi

# Leaf links: an absolute link at a file the install copies (one copied by
# do_install, one by a single-file cp) must never be written through, with the
# link scan on (refused) and with it off (the stage and the copy helpers hold).
for _lk in ".claude/commands/start-the-day.md" "scripts/generate-initial-plan.py"; do
  for _mode in refuse stripped layer3; do
    D="$RUN_TMP/st-leaf-$_mode-$(echo "$_lk" | tr '/.' '__')"; st_make_fixture "$D"
    mkdir -p "$D/$(dirname "$_lk")"
    printf 'outside original\n' > "$RUN_TMP/st-leaf-outside"
    rm -f "$D/$_lk"; ln -s "$RUN_TMP/st-leaf-outside" "$D/$_lk"
    if [[ "$_mode" == refuse ]]; then
      ST_ENV="" st_run "$D" --adopt
      if [[ "$ST_RC" -eq 3 && "$(cat "$RUN_TMP/st-leaf-outside")" == "outside original" ]] && grep -q "$_lk" "$RUN_TMP/st-run.out"; then
        pass "stage: a leaf link at $_lk that leaves the repo is refused, outside file untouched"
      else
        fail "stage: leaf link $_lk rc=$ST_RC or the outside file changed"
      fi
    else
      # Layers 1+3 (scan off) and layer 3 alone (scan and stage strip off), by
      # editing a copy of the installer; the shipped one has no such switch.
      if [[ "$_mode" == stripped ]]; then
        st_copy_sed 's/^  fx_symlink_preflight$/  :/'
      else
        st_copy_sed 's/^  fx_symlink_preflight$/  :/' 's/^  fx_strip_stage_links$/  :/'
      fi
      ST_ENV="" st_run "$D" --adopt
      st_copy_drop
      if [[ "$ST_RC" -eq 0 && "$(cat "$RUN_TMP/st-leaf-outside")" == "outside original" && -f "$D/$_lk" && ! -L "$D/$_lk" ]]; then
        pass "stage: with the safeguards edited out ($_mode), a leaf link at $_lk is replaced, never written through"
      else
        fail "stage: leaf link ($_mode) $_lk rc=$ST_RC, outside changed, or still a link"
      fi
    fi
  done
done

# --- Uninstall completion and fx-doctor collisions (safe-installer A5) ---
# Uninstall also takes the engine's marked sections out of CLAUDE.md and
# .gitignore and its hook entries out of .claude/settings.json, removes the
# requirements sidecar, and never goes through a link. fx-doctor collisions is
# read-only. Every write and delete path below has a planted-link case.
echo ""
echo "--- Uninstall: root files, settings, sidecar; fx-doctor collisions ---"

UD_DOCTOR="$REPO_ROOT/scripts/fx-doctor.sh"
ud_hash() { # content hash of every file outside .git and .autonomous-team
  (cd "$1" && find . \( -path ./.git -o -path ./.autonomous-team \) -prune -o -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -d' ' -f1)
}
ud_user_repo() { # <dir>: a repo with files of its own, including every root file the install merges into
  local d="$1"; rm -rf "$d"; mkdir -p "$d/scripts" "$d/.claude"; git -C "$d" init -q
  printf '#!/bin/sh\necho "my build"\n' > "$d/scripts/build.sh"
  printf '# my project\n\nsome notes\n' > "$d/CLAUDE.md"
  printf 'node_modules/\n.env\n' > "$d/.gitignore"
  python3 -c 'import json,sys; print(json.dumps({"permissions":{"allow":["Bash(ls)"]},"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"./my-hook.sh"}]}]}}, indent=4))' > "$d/.claude/settings.json"
  printf 'flask==3.0\n' > "$d/requirements.txt"
}
ud_run() { PF_RC=0; bash "$BOOTSTRAP" --repo acme/ud-own "$@" > "$RUN_TMP/ud-run.out" 2>&1 || PF_RC=$?; }
ud_un() { # <dir> [flags...] -> PF_RC, output in $RUN_TMP/ud-un.out
  local d="$1"; shift
  PF_RC=0; bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$d" "$@" > "$RUN_TMP/ud-un.out" 2>&1 || PF_RC=$?
}
ud_doc() { # <dir> [flags...] -> PF_RC, output in $RUN_TMP/ud-doc.out (stderr too)
  local d="$1"; shift
  PF_RC=0; bash "$UD_DOCTOR" collisions --repo-root "$d" "$@" > "$RUN_TMP/ud-doc.out" 2>&1 || PF_RC=$?
}
UD_PRE="$RUN_TMP/ud-pre"; ud_user_repo "$UD_PRE"
UD_BASE="$RUN_TMP/ud-base"; cp -a "$UD_PRE" "$UD_BASE"; ud_run "$UD_BASE"
UD_BASE_RC="$PF_RC"
ud_installed() { rm -rf "$1"; cp -a "$UD_BASE" "$1"; }
# What is left under the engine's install folders (files only), for "nothing of the engine remains".
ud_left() { (cd "$1" && find fx_engine hooks schemas .claude/agents .claude/commands scripts requirements-fulcrumaxe.txt templates -type f 2>/dev/null | LC_ALL=C sort | tr '\n' ' ' || true); }

# 1. A full install then uninstall leaves the repo as it was.
D="$RUN_TMP/ud-1"; ud_installed "$D"
if [[ "$UD_BASE_RC" -eq 0 ]] && grep -q "LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START" "$D/CLAUDE.md" && grep -q "sandbox.py" "$D/.claude/settings.json" && [[ -f "$D/requirements-fulcrumaxe.txt" ]]; then
  pass "uninstall: fixture install put the section, the hook entries and the sidecar in place"
else
  fail "uninstall: fixture install rc=$UD_BASE_RC or its root-file edits are missing"
fi
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_un "$D"
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" ]] \
   && grep -q "would take the engine's section out of CLAUDE.md" "$RUN_TMP/ud-un.out" \
   && grep -q "would take the engine's section out of .gitignore" "$RUN_TMP/ud-un.out" \
   && grep -q "engine hook entries out of .claude/settings.json" "$RUN_TMP/ud-un.out"; then
  pass "uninstall: the preview names the root-file edits and writes nothing (exit 10)"
else
  fail "uninstall: preview rc=$PF_RC or it changed the tree"
fi
ud_un "$D" --apply
# The copy of the settings made before the rewrite is the one file that is new.
UD_COPIES="$(find "$D/.claude" -name 'settings.json.before-uninstall-*' | wc -l)"
find "$D/.claude" -name 'settings.json.before-uninstall-*' -exec cmp -s {} "$UD_BASE/.claude/settings.json" \; -delete
if [[ "$PF_RC" -eq 0 && "$UD_COPIES" -eq 1 && "$(ud_hash "$D")" == "$(ud_hash "$UD_PRE")" && -z "$(ud_left "$D" | sed 's#scripts/build.sh##; s/ //g')" ]] \
   && [[ -z "$(find "$D" -name '.fx-*.tmp' -o -name '.engine-files.*' | head -1)" ]]; then
  pass "uninstall: install then uninstall leaves every file of the repo byte-identical (CLAUDE.md, .gitignore, settings.json, requirements.txt included)"
else
  fail "uninstall: round trip rc=$PF_RC, hash differs, or engine files remain: $(ud_left "$D")"
  diff -r -x .git -x .autonomous-team "$UD_PRE" "$D" 2>&1 | head -10 || true
fi

# 2. A user edit is kept; everything else goes.
D="$RUN_TMP/ud-2"; ud_installed "$D"
printf 'print("mine")\n' >> "$D/fx_engine/db.py"
printf 'flask==3.0\nextra==1\n' >> "$D/requirements-fulcrumaxe.txt"
printf '\n## after the engine section\nmy later notes\n' >> "$D/CLAUDE.md"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 && "$(ud_left "$D")" == "fx_engine/db.py requirements-fulcrumaxe.txt scripts/build.sh " ]] \
   && grep -q "kept (edited): fx_engine/db.py" "$RUN_TMP/ud-un.out" && grep -q "kept (edited): requirements-fulcrumaxe.txt" "$RUN_TMP/ud-un.out" \
   && ! grep -q "LOOP_BOOTSTRAP_TEAM_LEAD" "$D/CLAUDE.md" \
   && [[ "$(cat "$D/CLAUDE.md")" == "$(cat "$UD_PRE/CLAUDE.md"; printf '\n## after the engine section\nmy later notes\n')" ]]; then
  pass "uninstall: edited files are kept and named; text the user added after the section survives"
else
  fail "uninstall: edit case rc=$PF_RC, left: $(ud_left "$D")"
fi

# 3. An edited engine section is kept, with the reason.
D="$RUN_TMP/ud-3"; ud_installed "$D"
sed -i '0,/^## /s//## (edited) /' "$D/CLAUDE.md"
if cmp -s "$D/CLAUDE.md" "$UD_BASE/CLAUDE.md"; then sed -i 's/^### Start-of-Session Ritual/### Start-of-Session Ritual (mine)/' "$D/CLAUDE.md"; fi
SEC_BEFORE="$(cat "$D/CLAUDE.md")"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 && "$(cat "$D/CLAUDE.md")" == "$SEC_BEFORE" ]] && grep -q "kept (merged file): CLAUDE.md: the engine's section has been edited" "$RUN_TMP/ud-un.out"; then
  pass "uninstall: an edited engine section is left in place and reported"
else
  fail "uninstall: edited section rc=$PF_RC or CLAUDE.md changed"
fi

# 4. Marker problems keep the file; settings: only the exact entries go.
D="$RUN_TMP/ud-4"; ud_installed "$D"
grep -v "LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END" "$D/CLAUDE.md" > "$RUN_TMP/ud-4.md" || true; cp "$RUN_TMP/ud-4.md" "$D/CLAUDE.md"
python3 - "$D" <<'UD_SET_PY'
import json, sys
p = sys.argv[1] + "/.claude/settings.json"
d = json.load(open(p))
# the engine's command under a matcher the install never uses still runs a file that is going
d["hooks"]["PreToolUse"].append({"matcher": "Glob", "hooks": [{"type": "command", "command": 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'}]})
json.dump(d, open(p, "w"), indent=4)
open(p, "a").write("\n")
UD_SET_PY
CL_BEFORE="$(cat "$D/CLAUDE.md")"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 && "$(cat "$D/CLAUDE.md")" == "$CL_BEFORE" ]] && grep -q "kept (merged file): .*CLAUDE.md" "$RUN_TMP/ud-un.out" \
   && python3 - "$D" <<'UD_CHK_PY'
import json, sys
d = json.load(open(sys.argv[1] + "/.claude/settings.json"))
pre = d["hooks"]["PreToolUse"]
cmds = [(e["matcher"], h["command"]) for e in pre for h in e["hooks"]]
ok = ("Bash", "./my-hook.sh") in cmds and not any("sandbox.py" in c for m, c in cmds)
ok = ok and "SubagentStop" not in d["hooks"] and d["permissions"] == {"allow": ["Bash(ls)"]}
sys.exit(0 if ok else 1)
UD_CHK_PY
then
  pass "uninstall: a doubled/missing marker keeps CLAUDE.md; settings lose every hook on a removed file (user hook and permissions stay)"
else
  fail "uninstall: marker/settings case rc=$PF_RC"
fi

# 5. A crafted manifest cannot get the user's own template-named files deleted.
D="$RUN_TMP/ud-5"; ud_user_repo "$D"; mkdir -p "$D/templates" "$D/.autonomous-team"
printf '{"x": 1}\n' > "$D/templates/jsonl-rotation.json"
python3 - "$D" <<'UD_CRAFT_PY'
import hashlib, json, sys
d = sys.argv[1]
ent = lambda p: {"path": p, "sha256": hashlib.sha256(open(d + "/" + p, "rb").read()).hexdigest()}
json.dump({"schema": 1, "engine_commit": "x", "files": [ent("requirements.txt"), ent("templates/jsonl-rotation.json")]}, open(d + "/.autonomous-team/engine-files.json", "w"))
UD_CRAFT_PY
BEFORE_ALL="$(ud_hash "$D")"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 && "$(ud_hash "$D")" == "$BEFORE_ALL" ]] && grep -c "kept (not verified against the engine)" "$RUN_TMP/ud-un.out" | grep -q '^2$'; then
  pass "uninstall: a manifest naming the user's requirements.txt and templates file (not the engine's template) deletes neither"
else
  fail "uninstall: crafted template entries rc=$PF_RC or a file changed"
fi

# 6. adopted-originals: the report prints the restore command, and it works.
D="$RUN_TMP/ud-6"; pf_make_fixture "$D"
ud_run --adopt "$D"
ud_un "$D" --apply
# Only a run's folder is offered for restoring, never the .gitignore beside them.
if [[ -f "$D/.autonomous-team/adopted-originals/.gitignore" ]] && ! grep -q 'adopted-originals/\.gitignore' "$RUN_TMP/ud-un.out"; then
  pass "uninstall: the restore commands name run folders only"
else
  fail "uninstall: a restore command names something that is not a run folder"
fi
if [[ "$PF_RC" -eq 0 ]] && grep -q "cp -a .autonomous-team/adopted-originals/" "$RUN_TMP/ud-un.out" && [[ ! -e "$D/scripts/setup-dev.sh" ]]; then
  # Every command offered has to work.
  UD_BAD=0
  while IFS= read -r UD_HINT; do
    (cd "$D" && eval "$UD_HINT") || UD_BAD=1
  done < <(grep -o 'cp -a .autonomous-team/adopted-originals/[^ ]*/\. \.' "$RUN_TMP/ud-un.out")
  if [[ "$UD_BAD" -eq 0 && "$(cat "$D/scripts/setup-dev.sh")" == "$(printf '#!/bin/sh\necho "my own setup"\n')" && "$(cat "$D/fx_engine/server.py")" == 'print("my server")' ]]; then
    pass "uninstall: adopted paths are reported with a restore command that brings the user's originals back"
  else
    fail "uninstall: the restore command did not bring the originals back"
  fi
else
  fail "uninstall: adopt case rc=$PF_RC or no restore hint"
fi

# 7. Planted links: nothing outside the repo is read into a write, written or deleted.
ud_link_case() { # <label> <setup-fn-body: shell run with D and OUT set> [<exit>]
  local label="$1" body="$2" want="${3:-0}" OUT="$RUN_TMP/ud-out" D="$RUN_TMP/ud-link"
  rm -rf "$OUT"; mkdir -p "$OUT"; ud_installed "$D"
  eval "$body"
  local oh; oh="$(cd "$OUT" && find . -type f -print0 | sort -z | xargs -0 -r sha256sum | sha256sum)"
  ud_un "$D" --apply
  local rc="$PF_RC" nh; nh="$(cd "$OUT" && find . -type f -print0 | sort -z | xargs -0 -r sha256sum | sha256sum)"
  # A linked settings file that runs engine files stops the run (exit 20) before anything goes.
  local said=kept; [[ "$want" -eq 0 ]] || said="blocked: "
  if [[ "$rc" -eq "$want" && "$nh" == "$oh" ]] && grep -q "$said" "$RUN_TMP/ud-un.out" \
     && { [[ "$want" -eq 0 ]] || [[ -f "$D/fx_engine/server.py" ]]; }; then
    pass "uninstall link: $label -> the file behind the link untouched (exit $want)"
  else
    fail "uninstall link: $label rc=$rc or the outside file changed"
  fi
}
ud_link_case "CLAUDE.md is a link" 'cp "$D/CLAUDE.md" "$OUT/target"; rm "$D/CLAUDE.md"; ln -s "$OUT/target" "$D/CLAUDE.md"'
ud_link_case ".gitignore is a link" 'cp "$D/.gitignore" "$OUT/target"; rm "$D/.gitignore"; ln -s "$OUT/target" "$D/.gitignore"'
ud_link_case ".claude/settings.json is a link" 'cp "$D/.claude/settings.json" "$OUT/target"; rm "$D/.claude/settings.json"; ln -s "$OUT/target" "$D/.claude/settings.json"' 20
ud_link_case ".claude is a link to a copy" 'cp -a "$D/.claude/." "$OUT/"; rm -rf "$D/.claude"; ln -s "$OUT" "$D/.claude"' 20
ud_link_case "scripts is a link to a copy" 'cp -a "$D/scripts/." "$OUT/"; rm -rf "$D/scripts"; ln -s "$OUT" "$D/scripts"'
ud_link_case "an owned file is a link to a copy" 'cp "$D/fx_engine/db.py" "$OUT/target"; rm "$D/fx_engine/db.py"; ln -s "$OUT/target" "$D/fx_engine/db.py"'
ud_link_case "the requirements sidecar is a link" 'cp "$D/requirements-fulcrumaxe.txt" "$OUT/target"; rm "$D/requirements-fulcrumaxe.txt"; ln -s "$OUT/target" "$D/requirements-fulcrumaxe.txt"'
ud_link_case "a dangling link stands where an owned file was" 'rm "$D/fx_engine/db.py"; ln -s "$OUT/nothing" "$D/fx_engine/db.py"'

# A link at .autonomous-team stops the run before the manifest is read.
D="$RUN_TMP/ud-link-at"; ud_installed "$D"; mkdir -p "$RUN_TMP/ud-at-out"; cp -a "$D/.autonomous-team/." "$RUN_TMP/ud-at-out/"
rm -rf "$D/.autonomous-team"; ln -s "$RUN_TMP/ud-at-out" "$D/.autonomous-team"
AT_BEFORE="$(pf_tree_hash "$RUN_TMP/ud-at-out")"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 20 && "$(pf_tree_hash "$RUN_TMP/ud-at-out")" == "$AT_BEFORE" && -f "$D/CLAUDE.md" ]] && grep -q "reason=manifest_path_unsafe" "$RUN_TMP/ud-un.out"; then
  pass "uninstall link: .autonomous-team as a link -> exit 20, nothing changed"
else
  fail "uninstall link: .autonomous-team link rc=$PF_RC"
fi

# No environment variable weakens a check: the helper's own root variable is ignored.
D="$RUN_TMP/ud-env"; ud_installed "$D"; rm -rf "$RUN_TMP/ud-env-out"; mkdir -p "$RUN_TMP/ud-env-out"
cp -a "$D/.claude/." "$RUN_TMP/ud-env-out/"; rm -rf "$D/.claude"; ln -s "$RUN_TMP/ud-env-out" "$D/.claude"
ENV_BEFORE="$(pf_tree_hash "$RUN_TMP/ud-env-out")"
PF_RC=0; FX_TARGET_ROOT="$RUN_TMP/ud-env-out" bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/ud-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 20 && "$(pf_tree_hash "$RUN_TMP/ud-env-out")" == "$ENV_BEFORE" ]]; then
  pass "uninstall: FX_TARGET_ROOT pointed past a linked .claude does not make the settings write go through"
else
  fail "uninstall: FX_TARGET_ROOT changed what the linked .claude check does (rc=$PF_RC)"
fi

# Neither script leaves bytecode or temp files in the engine checkout.
D="$RUN_TMP/ud-clean"; ud_installed "$D"; touch "$RUN_TMP/ud-marker"; sleep 1
ud_un "$D" --apply; ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ -z "$(find "$REPO_ROOT/loop-bootstrap" "$REPO_ROOT/scripts" -newer "$RUN_TMP/ud-marker" 2>/dev/null | head -1)" ]]; then
  pass "uninstall and doctor write nothing into the engine checkout (no bytecode, no temp files)"
else
  fail "uninstall or doctor wrote into the engine checkout: $(find "$REPO_ROOT/loop-bootstrap" "$REPO_ROOT/scripts" -newer "$RUN_TMP/ud-marker" 2>/dev/null | head -3 | tr '\n' ' ')"
fi

# 8. fx-doctor collisions.
# 8a. Clean repo (nothing of the engine yet, nothing in the way).
D="$RUN_TMP/ud-doc-clean"; ud_user_repo "$D"
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 0 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" ]] && grep -q "^clashes .*: none" "$RUN_TMP/ud-doc.out" && grep -q "^markers and root files .*: none" "$RUN_TMP/ud-doc.out"; then
  pass "doctor: a clean repo -> exit 0, every section 'none', nothing written"
else
  fail "doctor: clean repo rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"
fi
# 8b. Colliding repo.
D="$RUN_TMP/ud-doc-clash"; pf_make_fixture "$D"
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" ]] \
   && grep -q "scripts/setup-dev.sh" "$RUN_TMP/ud-doc.out" && grep -q "fx_engine/server.py" "$RUN_TMP/ud-doc.out" \
   && grep -q ".claude/commands/start-the-day.md" "$RUN_TMP/ud-doc.out" && ! grep -q "scripts/build.sh" "$RUN_TMP/ud-doc.out"; then
  pass "doctor: colliding repo -> exit 10, names each clashing path (not the user's other files), nothing written"
else
  fail "doctor: colliding repo rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"
fi
# 8c. Edited owned file, no clash.
D="$RUN_TMP/ud-doc-edit"; ud_installed "$D"; printf 'print("mine")\n' >> "$D/fx_engine/db.py"
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" ]] && grep -q "fx_engine/db.py  (changed since the install" "$RUN_TMP/ud-doc.out" && grep -q "^clashes .*: none" "$RUN_TMP/ud-doc.out"; then
  pass "doctor: an edited installed file -> exit 10, listed under 'edited', no clash, nothing written"
else
  fail "doctor: edited repo rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"
fi
# 8d. A repo that carries an unedited install is clean.
D="$RUN_TMP/ud-doc-installed"; ud_installed "$D"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 0 ]]; then pass "doctor: an unedited install is clean (exit 0)"; else fail "doctor: unedited install rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"; fi
# 8e. Links, one in each kind of place.
D="$RUN_TMP/ud-doc-links"; ud_installed "$D"; printf 'x\n' > "$RUN_TMP/ud-doc-target"
ln -s "$RUN_TMP/ud-doc-target" "$D/scripts/planted-link.sh"; rm "$D/CLAUDE.md"; ln -s "$RUN_TMP/ud-doc-target" "$D/CLAUDE.md"
mkdir -p "$RUN_TMP/ud-doc-dir"; rm -rf "$D/hooks"; ln -s "$RUN_TMP/ud-doc-dir" "$D/hooks"
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" && "$(cat "$RUN_TMP/ud-doc-target")" == x ]] \
   && grep -q "scripts/planted-link.sh" "$RUN_TMP/ud-doc.out" && grep -q "^  CLAUDE.md  (->" "$RUN_TMP/ud-doc.out" && grep -q "^  hooks  (a link" "$RUN_TMP/ud-doc.out"; then
  pass "doctor: a link under a payload folder, a linked payload folder and a linked CLAUDE.md are each listed; nothing followed or written"
else
  fail "doctor: links rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"
fi
# 8f. Marker problems.
D="$RUN_TMP/ud-doc-marker"; ud_installed "$D"
grep -v "LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END" "$D/CLAUDE.md" > "$RUN_TMP/ud-doc-md" || true; cp "$RUN_TMP/ud-doc-md" "$D/CLAUDE.md"
printf '{ not json' > "$D/.claude/settings.json"
BEFORE_ALL="$(pf_tree_hash "$D")"
ud_doc "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 10 && "$(pf_tree_hash "$D")" == "$BEFORE_ALL" ]] && grep -q "CLAUDE.md" "$RUN_TMP/ud-doc.out" && grep -q "settings.json: not valid JSON" "$RUN_TMP/ud-doc.out"; then
  pass "doctor: a broken marker pair and an invalid settings.json are listed (exit 10), nothing written"
else
  fail "doctor: marker case rc=$PF_RC"; cat "$RUN_TMP/ud-doc.out"
fi
# 8g. Exit codes: no engine checkout, a wrong one, bad usage, help.
D="$RUN_TMP/ud-doc-clean"
ud_doc "$D"
if [[ "$PF_RC" -eq 20 ]] && grep -q "reason=engine_root_missing" "$RUN_TMP/ud-doc.out"; then pass "doctor: no --engine-root and nothing found -> exit 20, reason named"; else fail "doctor: no engine root rc=$PF_RC"; fi
ud_doc "$D" --engine-root "$RUN_TMP"
if [[ "$PF_RC" -eq 20 ]] && grep -q "reason=engine_root_invalid" "$RUN_TMP/ud-doc.out"; then pass "doctor: a directory that is not an engine checkout -> exit 20"; else fail "doctor: invalid engine root rc=$PF_RC"; fi
PF_RC=0; bash "$UD_DOCTOR" frobnicate > /dev/null 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 2 ]]; then pass "doctor: an unknown subcommand -> exit 2"; else fail "doctor: unknown subcommand rc=$PF_RC"; fi
# Read all of the help first: grep -q stops at its match, and under pipefail a
# help longer than one write then fails with a broken pipe.
if grep -q "^Exit codes" <<<"$(bash "$UD_DOCTOR" --help)" && grep -q "^Exit codes" <<<"$(bash "$UNINSTALL" --help)"; then pass "doctor and uninstall: --help documents the exit codes"; else fail "doctor/uninstall: --help lacks the exit codes"; fi
# The marker lines the two scripts look for are the ones bootstrap writes.
UD_MARK_OK=true
for m in '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->' '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->' '# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>' '# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<'; do
  grep -qF "$m" "$BOOTSTRAP" && grep -qF "$m" "$UNINSTALL" && grep -qF "$m" "$UD_DOCTOR" || UD_MARK_OK=false
done
if [[ "$UD_MARK_OK" == true ]]; then pass "doctor and uninstall: the four marker lines match bootstrap's"; else fail "doctor/uninstall: a marker line differs from bootstrap's"; fi

# --- A5 review fixes: pipes and sockets, the delete-time re-check, hook objects, manifest rewrite ---
echo ""
echo "--- Uninstall: non-regular files, re-check at delete time, customised hooks ---"

# A pipe or socket at a listed path must not hang the open: every run finishes and keeps it.
ud_bounded() { PF_RC=0; timeout --kill-after=5s 60 "$@" > "$RUN_TMP/ud-bounded.out" 2>&1 || PF_RC=$?; }
D="$RUN_TMP/ud-fifo"; ud_installed "$D"
rm -f "$D/fx_engine/db.py" "$D/scripts/update-apply.sh" "$D/scripts/start-the-day.sh" "$D/hooks/sandbox.py" "$D/CLAUDE.md"
mkfifo "$D/fx_engine/db.py" "$D/CLAUDE.md"
(cd "$D/scripts" && python3 -c 'import socket; s = socket.socket(socket.AF_UNIX); s.bind("update-apply.sh")')
UD_NODE=""
if mknod "$D/hooks/sandbox.py" c 1 3 2>/dev/null; then UD_NODE=" and a device node"; fi
ud_bounded bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D"
UD_P_RC="$PF_RC"; UD_P_OUT="$(cat "$RUN_TMP/ud-bounded.out")"
ud_bounded bash "$UNINSTALL" --engine-root "$REPO_ROOT" --repo-root "$D" --apply
UD_A_RC="$PF_RC"; UD_A_OUT="$(cat "$RUN_TMP/ud-bounded.out")"
if [[ "$UD_P_RC" -eq 10 && "$UD_A_RC" -eq 0 && -p "$D/fx_engine/db.py" && -p "$D/CLAUDE.md" && -S "$D/scripts/update-apply.sh" ]] \
   && grep -q "kept (not removable.*: fx_engine/db.py" <<< "$UD_A_OUT" && grep -q "kept (not removable.*: scripts/update-apply.sh" <<< "$UD_A_OUT" \
   && grep -q "kept (merged file): .*CLAUDE.md" <<< "$UD_A_OUT"; then
  pass "uninstall: a pipe${UD_NODE:-}, a socket and a pipe at CLAUDE.md finish promptly (preview and --apply) and are kept"
else
  fail "uninstall: non-regular files preview rc=$UD_P_RC apply rc=$UD_A_RC (124/137 = hung)"
fi
ud_bounded bash "$UD_DOCTOR" collisions --repo-root "$D" --engine-root "$REPO_ROOT" --repo acme/ud-own
if [[ "$PF_RC" -eq 10 ]] && grep -q "fx_engine/db.py  (not a regular file" "$RUN_TMP/ud-bounded.out" && grep -q "scripts/update-apply.sh  (not a regular file" "$RUN_TMP/ud-bounded.out"; then
  pass "doctor: a pipe and a socket at listed paths finish promptly and are reported as not regular"
else
  fail "doctor: non-regular files rc=$PF_RC (124/137 = hung)"; cat "$RUN_TMP/ud-bounded.out"
fi

# The delete-time re-check, with faults injected by editing a copy of the script (never a variable).
ud_copy_uninstall() { # <python-replace-old> <python-replace-new> -> $UD_COPY
  UD_COPY="$RUN_TMP/uninstall-ud-copy.sh"
  python3 - "$UNINSTALL" "$UD_COPY" "$1" "$2" <<'UD_COPY_PY'
import sys
src, dst, old, new = sys.argv[1:5]
t = open(src).read()
if old not in t:
    sys.exit("injection point not found")
open(dst, "w").write(t.replace(old, new.replace("@@", "\n"), 1))
UD_COPY_PY
}
UD_AT='        if not delete_verified(rel, by_path[rel]["sha256"]):'
D="$RUN_TMP/ud-late-edit"; ud_installed "$D"
ud_copy_uninstall "$UD_AT" '        if rel == "fx_engine/db.py": open(os.path.join(root, rel), "ab").write(b"late edit\n")@@'"$UD_AT"
PF_RC=0; bash "$UD_COPY" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/ud-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && "$(tail -c 10 "$D/fx_engine/db.py")" == "late edit"* ]] && grep -q "late edit" "$D/fx_engine/db.py" \
   && grep -q "kept (changed while running): fx_engine/db.py" "$RUN_TMP/ud-un.out" && [[ ! -e "$D/fx_engine/server.py" ]]; then
  pass "uninstall: a file edited between classification and delete is kept (hash re-checked on the open file); the rest is removed"
else
  fail "uninstall: late edit rc=$PF_RC, or the edited file was removed"
fi
D="$RUN_TMP/ud-late-swap"; ud_installed "$D"; printf 'outside\n' > "$RUN_TMP/ud-late-outside"
ud_copy_uninstall "$UD_AT" '        if rel == "fx_engine/db.py": os.unlink(os.path.join(root, rel)); os.symlink("'"$RUN_TMP"'/ud-late-outside", os.path.join(root, rel))@@'"$UD_AT"
PF_RC=0; bash "$UD_COPY" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/ud-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && -L "$D/fx_engine/db.py" && "$(cat "$RUN_TMP/ud-late-outside")" == outside ]] && grep -q "kept (changed while running): fx_engine/db.py" "$RUN_TMP/ud-un.out"; then
  pass "uninstall: a file swapped for a link after classification is neither followed nor removed"
else
  fail "uninstall: late swap rc=$PF_RC"
fi
# Same content, different file: the name must still be the file that was read.
D="$RUN_TMP/ud-late-inode"; ud_installed "$D"
UD_LST='            lst = os.stat(parts[-1], dir_fd=dfd, follow_symlinks=False)'
ud_copy_uninstall "$UD_LST" '            if parts[-1] == "db.py": os.unlink(parts[-1], dir_fd=dfd); os.close(os.open(parts[-1], os.O_CREAT | os.O_WRONLY, 0o644, dir_fd=dfd))@@'"$UD_LST"
PF_RC=0; bash "$UD_COPY" --engine-root "$REPO_ROOT" --repo-root "$D" --apply > "$RUN_TMP/ud-un.out" 2>&1 || PF_RC=$?
if [[ "$PF_RC" -eq 0 && -f "$D/fx_engine/db.py" && ! -s "$D/fx_engine/db.py" ]] && grep -q "kept (changed while running): fx_engine/db.py" "$RUN_TMP/ud-un.out"; then
  pass "uninstall: a different file under the same name at unlink time (inode compare on the directory fd) is kept"
else
  fail "uninstall: late replacement rc=$PF_RC, the new file was removed"
fi

# A hook the user gave a timeout still runs a file that is going, so it goes too.
D="$RUN_TMP/ud-hook"; ud_installed "$D"
python3 - "$D" <<'UD_HOOK_PY'
import json, sys
p = sys.argv[1] + "/.claude/settings.json"
d = json.load(open(p))
for e in d["hooks"]["PreToolUse"]:
    if e["matcher"] == "Bash":
        for h in e["hooks"]:
            if "sandbox.py" in h["command"]:
                h["timeout"] = 5
open(p, "w").write(json.dumps(d, indent=4) + "\n")
UD_HOOK_PY
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 ]] && python3 - "$D" <<'UD_HOOK_CHK'
import json, sys
d = json.load(open(sys.argv[1] + "/.claude/settings.json"))
ok = "sandbox.py" not in json.dumps(d) and "SubagentStop" not in d.get("hooks", {})
sys.exit(0 if ok else 1)
UD_HOOK_CHK
then
  pass "uninstall: a sandbox hook with an extra key (timeout) goes with the file it runs"
else
  fail "uninstall: hook with a timeout rc=$PF_RC"
fi

# The manifest that is kept is rewritten through the directory chain: valid, mode 644, no temp left.
D="$RUN_TMP/ud-mf"; ud_installed "$D"; printf 'print("mine")\n' >> "$D/fx_engine/db.py"
ud_un "$D" --apply
if [[ "$PF_RC" -eq 0 && -z "$(find "$D/.autonomous-team" -name '.engine-files.*' | head -1)" ]] \
   && [[ "$(stat -c %a "$D/.autonomous-team/engine-files.json" 2>/dev/null || stat -f %Lp "$D/.autonomous-team/engine-files.json")" == 644 ]] \
   && python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); sys.exit(0 if [e["path"] for e in m["files"]]==["fx_engine/db.py"] else 1)' "$D/.autonomous-team/engine-files.json"; then
  pass "uninstall: the kept manifest lists only what was kept, is mode 644 and leaves no temp file"
else
  fail "uninstall: kept manifest rc=$PF_RC"
fi

# --- Summary ---
echo ""
echo "=== Results: $PASS passed, $FAIL failed ==="

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
