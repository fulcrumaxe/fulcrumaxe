#!/usr/bin/env bash
# tests/test_seed_memories.sh — the engine's seeded memories go to the user's
# Claude Code project memory for the repo's final path, never into the repo.
#
# Real bootstrap runs, real git; the slug rule is the one this repo implements
# (every non-alphanumeric character becomes "-"), not a live Claude Code.
set -euo pipefail
unset FX_SKIP_MEMORY_SEED
export LOOP_BOOTSTRAP_LAYOUT=1
export FX_FORBID_MODEL_CALLS=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$REPO_ROOT/loop-bootstrap/bootstrap.sh"
SEEDER="$REPO_ROOT/scripts/seed-memories.sh"
WORK="$(mktemp -d /tmp/test_seed_memories.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
export CLAUDE_CONFIG_DIR="$WORK/cfg"
export BOOTSTRAP_SKIP_TEAMLOG=1

PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL + 1)); }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }
slug() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
# Files named .claude/projects/... anywhere in the repo, outside .git.
stray() { find "$1" -path '*/.claude/projects*' -not -path '*/.git/*' | head -1; }

TMP_INSTALL="$WORK/guests/g.1_x/work"
mkdir -p "$TMP_INSTALL"
git -C "$TMP_INSTALL" init -q
printf '# p\n' > "$TMP_INSTALL/CLAUDE.md"
git -C "$TMP_INSTALL" add -A
git -C "$TMP_INSTALL" -c user.name=t -c user.email=t@t commit -q -m base
TMP_REAL="$(cd "$TMP_INSTALL" && pwd -P)"

echo "--- fresh install seeds into the user's project memory ---"
bash "$BOOTSTRAP" --repo acme/widget "$TMP_INSTALL" > "$WORK/boot1.log" 2>&1 || { bad "bootstrap exits 0"; tail -30 "$WORK/boot1.log"; }
MEM_TMP="$CLAUDE_CONFIG_DIR/projects/$(slug "$TMP_REAL")/memory"
check "memory dir exists at <config>/projects/<slug>/memory" test -d "$MEM_TMP"
check "transferable seed present" test -f "$MEM_TMP/feedback_no_nested_coordinator.md"
check "hardwire-candidate seed absent" test ! -e "$MEM_TMP/feedback_no_runaway_loops.md"
check "index lists the seeded file" grep -qF '(feedback_no_nested_coordinator.md)' "$MEM_TMP/MEMORY.md"
check "nothing under .claude/projects in the repo" test -z "$(stray "$TMP_INSTALL")"
git -C "$TMP_INSTALL" add -A 2>/dev/null || true
check "git stages nothing under .claude/projects" test -z "$(git -C "$TMP_INSTALL" diff --cached --name-only | grep '^\.claude/projects/' || true)"
check "seed source shipped inside the engine tree" test -f "$TMP_INSTALL/templates/memory-seed/feedback_no_nested_coordinator.md"
check "adopter .gitignore ignores .claude/projects/" grep -qx '\.claude/projects/' "$TMP_INSTALL/.gitignore"

echo "--- learned files survive an update; deleted seeds come back; new seeds are added ---"
printf -- '---\nname: learned\ndescription: "x"\n---\nlearned body\n' > "$MEM_TMP/learned_thing.md"
printf -- '- [learned](learned_thing.md) — mine\n' >> "$MEM_TMP/MEMORY.md"
echo "engine edited this" >> "$MEM_TMP/feedback_no_nested_coordinator.md"
rm -f "$MEM_TMP/feedback_always_parallelize.md"
cp "$MEM_TMP/MEMORY.md" "$WORK/index_before.md"
cp "$MEM_TMP/feedback_no_nested_coordinator.md" "$WORK/edited.md"
printf -- '---\nname: brand-new\ndescription: "a lesson added in a later engine"\ntier: transferable\n---\nbody\n' > "$WORK/feedback_brand_new.md"
bash "$BOOTSTRAP" --repo acme/widget "$TMP_INSTALL" > "$WORK/boot2.log" 2>&1 || { bad "update exits 0"; tail -30 "$WORK/boot2.log"; }
cp "$WORK/feedback_brand_new.md" "$TMP_INSTALL/templates/memory-seed/feedback_brand_new.md"
bash "$SEEDER" --repo "$TMP_INSTALL" --seeds "$TMP_INSTALL/templates/memory-seed" > /dev/null
check "learned file survives" grep -q 'learned body' "$MEM_TMP/learned_thing.md"
check "edited seed is not overwritten" cmp -s "$MEM_TMP/feedback_no_nested_coordinator.md" "$WORK/edited.md"
check "deleted seed is added back" test -f "$MEM_TMP/feedback_always_parallelize.md"
check "new seed is added" test -f "$MEM_TMP/feedback_brand_new.md"
check "index gains the new entry" grep -qF '(feedback_brand_new.md) — a lesson added in a later engine' "$MEM_TMP/MEMORY.md"
check "existing index lines unchanged" bash -c 'n=$(wc -l < "$1"); head -n "$n" "$2" | cmp -s - "$1" || { echo "--- lines before:"; cat "$1"; false; }' _ "$WORK/index_before.md" "$MEM_TMP/MEMORY.md"
check "learned index line kept once" test "$(grep -cF '(learned_thing.md)' "$MEM_TMP/MEMORY.md")" = 1
bash "$SEEDER" --repo "$TMP_INSTALL" --seeds "$TMP_INSTALL/templates/memory-seed" > /dev/null
check "no duplicate index line on re-run" test "$(grep -cF '(feedback_brand_new.md)' "$MEM_TMP/MEMORY.md")" = 1
check "still nothing under .claude/projects in the repo" test -z "$(stray "$TMP_INSTALL")"

echo "--- install at a temp path, then move: memory ends under the final path ---"
FINAL="$WORK/final/my.repo"
mkdir -p "$WORK/final"
mv "$TMP_INSTALL" "$FINAL"
FINAL_REAL="$(cd "$FINAL" && pwd -P)"
MEM_FINAL="$CLAUDE_CONFIG_DIR/projects/$(slug "$FINAL_REAL")/memory"
check "no memory yet under the final path" test ! -d "$MEM_FINAL"
bash "$FINAL/scripts/seed-memories.sh" --repo "$FINAL" --seeds "$FINAL/templates/memory-seed" > /dev/null
check "memory seeded under the final path" test -f "$MEM_FINAL/feedback_no_nested_coordinator.md"
check "final path never appears inside the repo" test -z "$(stray "$FINAL")"
check "first engine start does the seeding" grep -q 'seed-memories.sh' "$FINAL/scripts/start-the-day.sh"

echo "--- guards ---"
check "FX_SKIP_MEMORY_SEED=1 is a no-op" bash -c 'FX_SKIP_MEMORY_SEED=1 CLAUDE_CONFIG_DIR="$1/skipcfg" bash "$2" --repo "$3" --seeds "$3/templates/memory-seed" >/dev/null && test ! -e "$1/skipcfg"' _ "$WORK" "$SEEDER" "$FINAL"
check "refuses a config dir inside the repo" bash -c '! CLAUDE_CONFIG_DIR="$1/.claude" bash "$2" --repo "$1" --seeds "$1/templates/memory-seed" >/dev/null 2>&1' _ "$FINAL" "$SEEDER"

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
