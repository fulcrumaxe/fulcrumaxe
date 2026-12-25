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
slug() { local p="${1//$'\n'/-}"; printf '%s' "$p" | sed 's/[^A-Za-z0-9]/-/g'; }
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
check "existing index lines unchanged" bash -c 'grep -vF "(feedback_brand_new.md)" "$2" | cmp -s - "$1"' _ "$WORK/index_before.md" "$MEM_TMP/MEMORY.md"
check "the new line stands in the engine's order" bash -c 'grep -A1 -F "(feedback_brand_new.md)" "$1" | tail -1 | grep -q "](feedback_"' _ "$MEM_TMP/MEMORY.md"
check "learned index line kept once" test "$(grep -cF '(learned_thing.md)' "$MEM_TMP/MEMORY.md")" = 1
bash "$SEEDER" --repo "$TMP_INSTALL" --seeds "$TMP_INSTALL/templates/memory-seed" > /dev/null
check "no duplicate index line on re-run" test "$(grep -cF '(feedback_brand_new.md)' "$MEM_TMP/MEMORY.md")" = 1
check "still nothing under .claude/projects in the repo" test -z "$(stray "$TMP_INSTALL")"

echo "--- newer engine text: untouched notes take it, changed ones stay and are named ---"
S="$WORK/newer"; cp -r "$TMP_INSTALL/templates/memory-seed" "$S"
C="$WORK/cfg_up"; up() { CLAUDE_CONFIG_DIR="$C" bash "$SEEDER" --repo "$TMP_INSTALL" --seeds "$S" "$@" 2>&1; }
up >/dev/null
M="$C/projects/$(slug "$TMP_REAL")/memory"
a=feedback_brand_new.md; b=feedback_no_nested_coordinator.md; c=feedback_always_parallelize.md
printf 'my own words\n' >> "$M/$b"
printf -- '- [mine](x.md) — kept here\n' >> "$M/MEMORY.md"
sed -i.bak 's/^description: .*/description: "newer words"/' "$S/$a" && rm -f "$S/$a.bak"
echo "newer body" >> "$S/$b"
cp "$M/$b" "$WORK/mine.md"
OUT="$(up)"
check "an untouched note takes the new text" cmp -s "$M/$a" "$S/$a"
check "its index line follows" grep -qF "($a) — newer words" "$M/MEMORY.md"
check "a changed note stays" cmp -s "$M/$b" "$WORK/mine.md"
check "and is named" grep -qF "has other text for them: $b" <<<"$OUT"
check "the person's index line stays last" bash -c 'tail -1 "$1" | grep -qF "(x.md)"' _ "$M/MEMORY.md"
# An install from before the record: the last shipped hashes stand in for it.
rm -f "$M/.engine-seeds"
prev="$WORK/previous"; printf '%s  %s\n' "$( (sha256sum < "$M/$c" 2>/dev/null || shasum -a 256 < "$M/$c") | cut -d' ' -f1)" "$c" > "$prev"
echo "newer body" >> "$S/$c"
up --previous "$prev" >/dev/null
check "without a record, a note as last shipped takes the new text" cmp -s "$M/$c" "$S/$c"
check "without a record, a changed note stays" cmp -s "$M/$b" "$WORK/mine.md"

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

echo "--- refusals: symlinks, repo-internal paths, newline slug ---"
SEEDS_T="$WORK/seeds_t"; mkdir -p "$SEEDS_T"
printf -- '---\nname: s1\ndescription: "first"\n---\nbody\n' > "$SEEDS_T/s1.md"
# fresh_repo <name> — a clean repo dir; sets R (real path) and S (its slug).
fresh_repo() { R="$WORK/r_$1/repo"; mkdir -p "$R"; R="$(cd "$R" && pwd -P)"; S="$(slug "$R")"; }
# seed <cfg> [repo] — run the seeder; sets RC and ERR (stderr).
seed() { RC=0; ERR="$(CLAUDE_CONFIG_DIR="$1" bash "$SEEDER" --repo "${2:-$R}" --seeds "$SEEDS_T" 2>&1 >/dev/null)" || RC=$?; }
# nofiles <dir> — no regular file anywhere under <dir>
nofiles() { test -z "$(find "$1" -type f 2>/dev/null | head -1)"; }
has() { grep -q -- "$1" <<<"$2"; }

# (a) dangling MEMORY.md symlink
fresh_repo a; C="$WORK/cfg_a"; mkdir -p "$C/projects/$S/memory" "$WORK/out_a"
ln -s "$WORK/out_a/target.md" "$C/projects/$S/memory/MEMORY.md"
seed "$C"
check "(a) dangling MEMORY.md symlink refused, exit 3" test "$RC" = 3
check "(a) refusal names the symlink on stderr" has "refused (symlink)" "$ERR"
check "(a) target outside not created" test ! -e "$WORK/out_a/target.md"
check "(a) no seed written" test ! -e "$C/projects/$S/memory/s1.md"

# (b) memory dir is a symlink
fresh_repo b; C="$WORK/cfg_b"; mkdir -p "$C/projects/$S" "$WORK/out_b"
ln -s "$WORK/out_b" "$C/projects/$S/memory"
seed "$C"
check "(b) memory symlink refused, exit 3" test "$RC" = 3
check "(b) nothing written through the symlink" nofiles "$WORK/out_b"

# (c) existing MEMORY.md symlink
fresh_repo c; C="$WORK/cfg_c"; mkdir -p "$C/projects/$S/memory" "$WORK/out_c"
printf -- '- [old](old.md)\n' > "$WORK/out_c/real_index.md"
cp "$WORK/out_c/real_index.md" "$WORK/index_c_before.md"
ln -s "$WORK/out_c/real_index.md" "$C/projects/$S/memory/MEMORY.md"
seed "$C"
check "(c) MEMORY.md symlink refused, exit 3" test "$RC" = 3
check "(c) symlink target unchanged" cmp -s "$WORK/out_c/real_index.md" "$WORK/index_c_before.md"
check "(c) no seed written" test ! -e "$C/projects/$S/memory/s1.md"

# projects symlinked into the repo
fresh_repo d; C="$WORK/cfg_d"; mkdir -p "$C" "$R/inrepo"
ln -s "$R/inrepo" "$C/projects"
seed "$C"
check "projects symlink into the repo refused (exit 2 or 3)" bash -c 'test "$1" = 2 -o "$1" = 3' _ "$RC"
check "projects symlink: nothing written in the repo" nofiles "$R/inrepo"
fresh_repo d2; C="$WORK/cfg_d2"; mkdir -p "$C" "$WORK/out_d2"
ln -s "$WORK/out_d2" "$C/projects"
seed "$C"
check "projects symlink elsewhere refused as a symlink, exit 3" test "$RC" = 3
check "projects symlink elsewhere: nothing written through it" nofiles "$WORK/out_d2"

# CLAUDE_CONFIG_DIR itself symlinked to the repo
fresh_repo e; mkdir -p "$R/cfgdir"; ln -s "$R/cfgdir" "$WORK/cfg_e"
seed "$WORK/cfg_e"
check "config dir symlinked to the repo refused (exit 2)" test "$RC" = 2
check "config-dir symlink: refusal says inside the repo" has "inside the repo" "$ERR"
check "config-dir symlink: nothing written in the repo" nofiles "$R/cfgdir"

# relative CLAUDE_CONFIG_DIR resolving into the repo, and one resolving elsewhere
fresh_repo f
RC=0; ERR="$(cd "$R" && CLAUDE_CONFIG_DIR=.claude-rel bash "$SEEDER" --repo "$R" --seeds "$SEEDS_T" 2>&1 >/dev/null)" || RC=$?
check "relative config dir into the repo refused, exit 2" test "$RC" = 2
check "relative config dir: repo untouched" test ! -e "$R/.claude-rel"
mkdir -p "$WORK/rel_base"
RC=0; (cd "$WORK/rel_base" && CLAUDE_CONFIG_DIR=relcfg bash "$SEEDER" --repo "$R" --seeds "$SEEDS_T" >/dev/null 2>&1) || RC=$?
check "relative config dir outside the repo works" test "$RC" = 0
check "relative config dir lands under the cwd" test -f "$WORK/rel_base/relcfg/projects/$(slug "$R")/memory/s1.md"

# a sibling dir sharing the repo's name as a string prefix is NOT inside the repo
fresh_repo g; mkdir -p "${R}-sibling"
seed "${R}-sibling/cfg"
check "string-prefix sibling of the repo is allowed" test "$RC" = 0

# newline in the repo path maps to "-"
NL="$WORK/r_nl/re"$'\n'"po"; mkdir -p "$NL"; NLR="$(cd "$NL" && pwd -P)"
C="$WORK/cfg_nl"; seed "$C" "$NLR"
check "newline repo path seeds (exit 0)" test "$RC" = 0
check "newline in the path becomes - in the slug" test -f "$C/projects/$(slug "$NLR")/memory/s1.md"
check "only one project dir created" test "$(find "$C/projects" -mindepth 1 -maxdepth 1 | wc -l)" = 1

# states: seeded, then skipped-exists, each with a user-visible line
fresh_repo h; C="$WORK/cfg_h"
OUT1="$(CLAUDE_CONFIG_DIR="$C" bash "$SEEDER" --repo "$R" --seeds "$SEEDS_T" 2>&1)"
OUT2="$(CLAUDE_CONFIG_DIR="$C" bash "$SEEDER" --repo "$R" --seeds "$SEEDS_T" 2>&1)"
check "state seeded prints 'seeded'" has "seed-memories: seeded 1" "$OUT1"
check "state skipped-exists prints 'skipped'" has "seed-memories: skipped" "$OUT2"
check "no temp files left behind" test -z "$(find "$C" -name '.seed.*' -o -name '.index.*' | head -1)"
# failed: the config dir cannot be created under a regular file
fresh_repo i; : > "$WORK/notadir"
seed "$WORK/notadir/cfg"
check "state failed exits non-zero (not a refusal code)" bash -c 'test "$1" != 0 -a "$1" != 2 -a "$1" != 3' _ "$RC"
check "state failed prints a reason" has "seed-memories: failed" "$ERR"

# start-the-day prints a warn line when seeding fails (only that block is run)
BLOCK="$WORK/std_block.sh"
{
  echo 'SCRIPT_DIR="$1"; PROJECT_ROOT="$2"; REPO_ROOT="$3"'
  awk '/^if \[\[ -f "\$SCRIPT_DIR\/seed-memories.sh"/{p=1} p{print} p&&/^fi$/{exit}' "$REPO_ROOT/scripts/start-the-day.sh"
} > "$BLOCK"
check "start-the-day seeding block extracted" grep -q 'memory seeding skipped' "$BLOCK"
fresh_repo j; mkdir -p "$WORK/std_cfg" "$WORK/std_out"; ln -s "$WORK/std_out" "$WORK/std_cfg/projects"
STD_OUT="$(CLAUDE_CONFIG_DIR="$WORK/std_cfg" bash "$BLOCK" "$FINAL/scripts" "$R" "$FINAL" 2>&1)"
check "start-the-day prints the warn line on failure" has "^warn: memory seeding skipped: seed-memories: refused" "$STD_OUT"
check "start-the-day warns once" test "$(printf '%s\n' "$STD_OUT" | grep -c '^warn:')" = 1
STD_OK="$(CLAUDE_CONFIG_DIR="$WORK/std_ok" bash "$BLOCK" "$FINAL/scripts" "$R" "$FINAL" 2>&1)"
check "start-the-day prints nothing on success" test -z "$STD_OK"

echo ""
echo "=== $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
