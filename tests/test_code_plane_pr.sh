#!/usr/bin/env bash
# tests/test_code_plane_pr.sh — hermetic tests for scripts/lib/code-plane-pr.sh
# and its two spawn-surface wirings (D#2442 PR-a).
#
# Every fixture is built with git plumbing (init / hash-object / mktree /
# commit-tree / update-ref) in a private mktemp -d — never checkout/switch/
# branch/reset/clean/worktree/restore, and never `gh` or a network push.
#
# Cases (names match the six disciplines in D#2442 Spec items 4-9, plus the
# prompt-reaches-the-executor check in item 10 and the worktree-registry
# check in item 14):
#   1. helper file exists and is executable   (item 1)
#   2. helper passes bash -n                  (item 2)
#   3. byte-identity divergence refuses        (item 4)
#   4. absent path accepted as new file        (item 5)
#   5. mode is read from ls-tree, not guessed  (item 6)
#   6. scratch path is private and per-call    (item 7)
#   7. no local ref moves, working tree intact (item 8)
#   8. no always-blocked verb in the helper    (item 9)
#   9. the route reaches an assembled executor prompt (item 10)
#  10. worktree registry records the code-plane branch alongside the
#      worktree's own branch (item 14)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HELPER="$REPO_ROOT/scripts/lib/code-plane-pr.sh"
# The fixtures commit; a CI runner has no git identity of its own.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

PASS=0
FAIL=0
_pass() { echo "PASS: $1"; PASS=$((PASS+1)); }
_fail() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }

# A private scratch area for THIS test run's own fixture files (never a
# fixed path — mktemp -d, same discipline the helper itself enforces).
TEST_SCRATCH="$(mktemp -d)"
trap 'rm -rf "$TEST_SCRATCH"' EXIT

# The tool is run from a copy that is its own project: its pushes go to local
# paths, which a mirroring project the tests may sit in would rightly refuse.
mkdir -p "$TEST_SCRATCH/tool/scripts"
cp -a "$REPO_ROOT/scripts/lib" "$TEST_SCRATCH/tool/scripts/lib"
HELPER="$TEST_SCRATCH/tool/scripts/lib/code-plane-pr.sh"

# ── Case 1/2: file exists, executable, syntactically valid ───────────────────
echo ""
echo "=== Case: helper exists, is executable, and parses ==="
if [[ -x "$HELPER" ]]; then
  _pass "scripts/lib/code-plane-pr.sh exists and is executable"
else
  _fail "scripts/lib/code-plane-pr.sh missing or not executable"
fi

if bash -n "$HELPER" 2>"$TEST_SCRATCH/bashn.err"; then
  _pass "bash -n scripts/lib/code-plane-pr.sh"
else
  _fail "bash -n scripts/lib/code-plane-pr.sh: $(cat "$TEST_SCRATCH/bashn.err")"
fi

# shellcheck source=scripts/lib/code-plane-pr.sh
source "$HELPER"

# ── Fixture builder: a bare, hermetic git repo with two divergent commits ────
# All construction is plumbing-only (no checkout/switch/branch/reset/clean/
# worktree/restore), per the same constraint the helper itself is under.
_fixture_repo() {
  local dir
  dir="$(mktemp -d)"
  git -C "$dir" init -q
  printf '%s\n' "$dir"
}

# ── Case: byte-identity divergence refuses (item 4) ──────────────────────────
echo ""
echo "=== Case: byte-identity divergence refuses ==="
FX4="$(_fixture_repo)"
BASE_BLOB_4="$(printf 'shared content, round one\n' | git -C "$FX4" hash-object -w --stdin)"
TARGET_BLOB_4="$(printf 'shared content, moved on the code plane\n' | git -C "$FX4" hash-object -w --stdin)"
TREE_BASE_4="$(printf '100644 blob %s\tshared.txt\n' "$BASE_BLOB_4" | git -C "$FX4" mktree)"
TREE_TARGET_4="$(printf '100644 blob %s\tshared.txt\n' "$TARGET_BLOB_4" | git -C "$FX4" mktree)"
COMMIT_BASE_4="$(git -C "$FX4" commit-tree "$TREE_BASE_4" -m base)"
COMMIT_TARGET_4="$(git -C "$FX4" commit-tree "$TREE_TARGET_4" -m target)"

LOCAL_EDIT_4="$TEST_SCRATCH/case4-local.txt"
printf 'an edit drafted against the stale base\n' > "$LOCAL_EDIT_4"

OUT4="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch test-branch --message "test divergence" "shared.txt=$LOCAL_EDIT_4" 2>"$TEST_SCRATCH/case4.err")"
RC4=$?

SHORT_BASE_4="${BASE_BLOB_4:0:7}"
SHORT_TARGET_4="${TARGET_BLOB_4:0:7}"

if [[ "$RC4" -eq 3 ]]; then
  _pass "build exits 3 (documented divergence code) on a diverged touched path"
else
  _fail "build: expected exit 3 on divergence, got $RC4 (stdout='$OUT4')"
fi
if [[ -z "$OUT4" ]]; then
  _pass "build prints no commit sha to stdout on divergence"
else
  _fail "build: expected empty stdout on divergence, got '$OUT4'"
fi
if grep -q "shared.txt" "$TEST_SCRATCH/case4.err"; then
  _pass "build's stderr names the diverged path"
else
  _fail "build's stderr does not name the diverged path: $(cat "$TEST_SCRATCH/case4.err")"
fi
if grep -q "$SHORT_BASE_4" "$TEST_SCRATCH/case4.err" && grep -q "$SHORT_TARGET_4" "$TEST_SCRATCH/case4.err"; then
  _pass "build's stderr names both short hashes"
else
  _fail "build's stderr missing one or both short hashes: $(cat "$TEST_SCRATCH/case4.err")"
fi

# ── Case: absent path accepted as new file, not a divergence (item 5) ────────
echo ""
echo "=== Case: absent path is accepted as new, not a divergence ==="
LOCAL_NEW_5="$TEST_SCRATCH/case5-new.txt"
printf 'brand new file, never seen on either plane\n' > "$LOCAL_NEW_5"

OUT5="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch test-branch --message "test new file" "brand-new.txt=$LOCAL_NEW_5" 2>"$TEST_SCRATCH/case5.err")"
RC5=$?

if [[ "$RC5" -eq 0 ]]; then
  _pass "build exits 0 for a path absent on the target ref"
else
  _fail "build: expected exit 0 for a new file, got $RC5: $(cat "$TEST_SCRATCH/case5.err")"
fi
if [[ "$OUT5" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "build prints a commit sha for the new-file case"
else
  _fail "build: expected a commit sha on stdout, got '$OUT5'"
fi
NEW_LINE_5="$(git -C "$FX4" ls-tree "$OUT5" -- brand-new.txt 2>/dev/null)"
if [[ -n "$NEW_LINE_5" ]]; then
  _pass "the built commit actually contains the new path"
else
  _fail "the built commit does not contain brand-new.txt"
fi

# A new (absent-on-target) path has no target mode to read, so `build` falls
# back to the local source file's own executable bit rather than a blind
# 100644 default. Prove that fallback with a second new path, chmod +x'd.
LOCAL_NEW_EXE_5="$TEST_SCRATCH/case5-new-exe.sh"
printf '#!/bin/sh\necho new and executable\n' > "$LOCAL_NEW_EXE_5"
chmod +x "$LOCAL_NEW_EXE_5"

OUT5B="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch test-branch --message "test new executable file" "brand-new-exe.sh=$LOCAL_NEW_EXE_5" 2>"$TEST_SCRATCH/case5b.err")"
RC5B=$?
if [[ "$RC5B" -eq 0 ]]; then
  _pass "build exits 0 for a new executable path"
else
  _fail "build failed for a new executable path: $(cat "$TEST_SCRATCH/case5b.err")"
fi
MODE_LINE_5B="$(git -C "$FX4" ls-tree "$OUT5B" -- brand-new-exe.sh 2>/dev/null)"
if [[ "$MODE_LINE_5B" == 100755\ * ]]; then
  _pass "a new path whose local source is chmod +x is written 100755, not defaulted 100644"
else
  _fail "a new executable path was not written 100755: '$MODE_LINE_5B'"
fi

# ── Case: the target added or deleted a listed path since --base-ref ─────────
echo ""
echo "=== Case: a path the target added or deleted since the base is a divergence ==="
FXA="$(_fixture_repo)"
_fxa_commit() { # <path=content>...; prints a parentless commit holding these
  local p
  for p in "$@"; do
    printf '100644 blob %s\t%s\n' "$(printf '%s\n' "${p#*=}" | git -C "$FXA" hash-object -w --stdin)" "${p%%=*}"
  done | git -C "$FXA" mktree \
    | { read -r t; GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t \
        GIT_COMMITTER_EMAIL=t@example.invalid git -C "$FXA" commit-tree "$t" -m c; }
}
A_BASE="$(_fxa_commit kept=same gone=old)"
A_TARGET="$(_fxa_commit kept=same added=theirs)"
_fxa_build() { # <repo-path> <content>; sets RC and writes $TEST_SCRATCH/fxa.err
  printf '%s\n' "$2" > "$TEST_SCRATCH/fxa.local"
  (cd "$FXA" && code_plane_pr build --base-ref "$A_BASE" --target-ref "$A_TARGET" --branch test-branch \
    --message m --skip-guards test "$1=$TEST_SCRATCH/fxa.local" >/dev/null 2>"$TEST_SCRATCH/fxa.err")
  RC=$?
}
_fxa_build added mine
if [[ "$RC" -eq 3 ]] && grep -q "diverged: added base=absent" "$TEST_SCRATCH/fxa.err"; then
  _pass "a path both sides added with other content is refused"
else
  _fail "add/add: rc=$RC $(cat "$TEST_SCRATCH/fxa.err")"
fi
_fxa_build added theirs
if [[ "$RC" -ne 3 ]] && ! grep -q diverged "$TEST_SCRATCH/fxa.err"; then
  _pass "the same content on both sides is no divergence"
else
  _fail "add/add, same content: rc=$RC $(cat "$TEST_SCRATCH/fxa.err")"
fi
for CONTENT in changed old; do
  _fxa_build gone "$CONTENT"
  if [[ "$RC" -eq 3 ]] && grep -q "diverged: gone base=.* target=absent" "$TEST_SCRATCH/fxa.err"; then
    _pass "a path the target deleted is not brought back (content: $CONTENT)"
  else
    _fail "deleted path ($CONTENT): rc=$RC $(cat "$TEST_SCRATCH/fxa.err")"
  fi
done
_fxa_build fresh mine
if [[ "$RC" -eq 0 ]]; then
  _pass "a path on neither side is still a new file"
else
  _fail "new path: rc=$RC $(cat "$TEST_SCRATCH/fxa.err")"
fi
rm -rf "$FXA"

# ── Case: mode is read from ls-tree, never guessed (item 6) ──────────────────
echo ""
echo "=== Case: file mode is read from git ls-tree, not guessed ==="
FX6="$(_fixture_repo)"
EXE_BLOB_6="$(printf '#!/bin/sh\necho original\n' | git -C "$FX6" hash-object -w --stdin)"
TREE_TARGET_6="$(printf '100755 blob %s\trun.sh\n' "$EXE_BLOB_6" | git -C "$FX6" mktree)"
COMMIT_TARGET_6="$(git -C "$FX6" commit-tree "$TREE_TARGET_6" -m "executable target")"

LOCAL_EDIT_6="$TEST_SCRATCH/case6-run.sh"
printf '#!/bin/sh\necho edited\n' > "$LOCAL_EDIT_6"

OUT6="$(cd "$FX6" && code_plane_pr build --target-ref "$COMMIT_TARGET_6" --base-ref "$COMMIT_TARGET_6" \
  --branch test-branch --message "edit an executable" "run.sh=$LOCAL_EDIT_6" 2>"$TEST_SCRATCH/case6.err")"
RC6=$?

if [[ "$RC6" -eq 0 ]]; then
  _pass "build succeeds when editing an existing 100755 path"
else
  _fail "build failed editing an existing 100755 path: $(cat "$TEST_SCRATCH/case6.err")"
fi
MODE_LINE_6="$(git -C "$FX6" ls-tree "$OUT6" -- run.sh 2>/dev/null)"
if [[ "$MODE_LINE_6" == 100755\ * ]]; then
  _pass "the built commit records mode 100755, read from the target ref (not guessed 100644)"
else
  _fail "the built commit does not preserve mode 100755: '$MODE_LINE_6'"
fi

# ── Case: self-verify scope refuses when the built commit doesn't actually
#          touch every requested path (exit 4) ───────────────────────────────
echo ""
echo "=== Case: scope self-check refuses when a requested path produces no diff ==="
FX7B="$(_fixture_repo)"
UNCHANGED_CONTENT_7B="content that will not actually change on disk\n"
UNCHANGED_BLOB_7B="$(printf "$UNCHANGED_CONTENT_7B" | git -C "$FX7B" hash-object -w --stdin)"
TREE_7B="$(printf '100644 blob %s\tunchanged.txt\n' "$UNCHANGED_BLOB_7B" | git -C "$FX7B" mktree)"
COMMIT_7B="$(git -C "$FX7B" commit-tree "$TREE_7B" -m "case 7b target")"

# The local file passed to `build` is byte-identical to what's already on the
# target ref for this path, so the built tree is identical to the target tree
# and the path drops out of `git diff --name-only` entirely — exactly the
# "requested but produced no diff" case the scope check (code-plane-pr.sh
# ~222-234) exists to catch.
LOCAL_UNCHANGED_7B="$TEST_SCRATCH/case7b-unchanged.txt"
printf "$UNCHANGED_CONTENT_7B" > "$LOCAL_UNCHANGED_7B"

OUT7B="$(cd "$FX7B" && code_plane_pr build --target-ref "$COMMIT_7B" --base-ref "$COMMIT_7B" \
  --branch test-branch --message "no-op write" "unchanged.txt=$LOCAL_UNCHANGED_7B" 2>"$TEST_SCRATCH/case7b.err")"
RC7B=$?

if [[ "$RC7B" -eq 4 ]]; then
  _pass "build exits 4 (documented scope-check code) when a requested path produces no diff"
else
  _fail "build: expected exit 4 on an empty-diff requested path, got $RC7B (stdout='$OUT7B')"
fi
if [[ -z "$OUT7B" ]]; then
  _pass "build prints no commit sha when the scope check fails"
else
  _fail "build: expected empty stdout on scope-check failure, got '$OUT7B'"
fi
if grep -qi "scope check" "$TEST_SCRATCH/case7b.err"; then
  _pass "build's stderr names the scope check as the reason for the refusal"
else
  _fail "build's stderr does not mention the scope check: $(cat "$TEST_SCRATCH/case7b.err")"
fi
rm -rf "$FX7B"

# ── Case: scratch path is private and per-invocation (item 7) ────────────────
echo ""
echo "=== Case: scratch/extraction path is private and per-invocation ==="
if grep -nE '(^|[^A-Za-z0-9_])/tmp/[A-Za-z0-9._-]+' "$HELPER" >/dev/null; then
  _fail "helper source contains a fixed /tmp/ literal"
else
  _pass "helper source contains no fixed /tmp/ literal (grep -nE confirms none)"
fi

DIR_A="$(cd "$FX6" && code_plane_pr extract --ref "$COMMIT_TARGET_6")"
DIR_B="$(cd "$FX6" && code_plane_pr extract --ref "$COMMIT_TARGET_6")"
if [[ -n "$DIR_A" && -n "$DIR_B" && "$DIR_A" != "$DIR_B" ]]; then
  _pass "two invocations of extract produce two distinct scratch directories"
else
  _fail "extract did not produce distinct scratch directories: A='$DIR_A' B='$DIR_B'"
fi
if [[ -f "$DIR_A/run.sh" && -f "$DIR_B/run.sh" ]]; then
  _pass "each extraction independently contains the target ref's tree"
else
  _fail "extraction did not populate the expected file in DIR_A or DIR_B"
fi
rm -rf "$DIR_A" "$DIR_B"

# ── Case: no local ref moves, working tree untouched (item 8) ────────────────
echo ""
echo "=== Case: no local ref moves and the working tree is untouched ==="
FX8="$(_fixture_repo)"
BLOB_8="$(printf 'content for the untouched-ref case\n' | git -C "$FX8" hash-object -w --stdin)"
TREE_8="$(printf '100644 blob %s\tfile8.txt\n' "$BLOB_8" | git -C "$FX8" mktree)"
COMMIT_8="$(git -C "$FX8" commit-tree "$TREE_8" -m "case 8 target")"

LOCAL_EDIT_8="$TEST_SCRATCH/case8-edit.txt"
printf 'edited content for case 8\n' > "$LOCAL_EDIT_8"

HEAD_BEFORE="$(git -C "$FX8" rev-parse HEAD 2>&1)"
HEAD_RC_BEFORE=$?
STATUS_BEFORE="$(git -C "$FX8" status --porcelain 2>&1)"

(cd "$FX8" && code_plane_pr build --target-ref "$COMMIT_8" --base-ref "$COMMIT_8" --branch test-branch --message "case 8" \
  "file8.txt=$LOCAL_EDIT_8" >/dev/null 2>&1) || true

HEAD_AFTER="$(git -C "$FX8" rev-parse HEAD 2>&1)"
HEAD_RC_AFTER=$?
STATUS_AFTER="$(git -C "$FX8" status --porcelain 2>&1)"

if [[ "$HEAD_BEFORE" == "$HEAD_AFTER" && "$HEAD_RC_BEFORE" -eq "$HEAD_RC_AFTER" ]]; then
  _pass "git rev-parse HEAD is identical before and after a build run"
else
  _fail "HEAD changed: before='$HEAD_BEFORE'(rc=$HEAD_RC_BEFORE) after='$HEAD_AFTER'(rc=$HEAD_RC_AFTER)"
fi
if [[ "$STATUS_BEFORE" == "$STATUS_AFTER" ]]; then
  _pass "git status --porcelain is identical before and after a build run"
else
  _fail "working tree status changed: before='$STATUS_BEFORE' after='$STATUS_AFTER'"
fi

# ── Case: no always-blocked git verb appears in the helper (item 9) ──────────
echo ""
echo "=== Case: helper contains none of the seven always-blocked verbs ==="
if grep -nE 'git +(checkout|switch|branch|reset|clean|worktree|restore)\b' "$HELPER" >/dev/null; then
  _fail "helper source contains an always-blocked git verb"
else
  _pass "helper source contains none of the seven always-blocked git verbs"
fi

# ── Case: the route reaches an assembled executor prompt (item 10) ───────────
echo ""
echo "=== Case: the route reaches an assembled executor prompt ==="
RENDER_OUT="$TEST_SCRATCH/render.out"
RENDER_ERR="$TEST_SCRATCH/render.err"
(
  cd "$REPO_ROOT" && \
  SPAWN_PROMPT_JSON='{"role":"executor","discussion":1,"task_prompt":"X"}' \
    PYTHONPATH="$REPO_ROOT" python3 -m fx_engine.prompt_builder render \
    > "$RENDER_OUT" 2> "$RENDER_ERR"
)
RENDER_RC=$?

if [[ "$RENDER_RC" -eq 0 ]]; then
  _pass "fx_engine.prompt_builder render exits 0 for the executor role"
else
  _fail "fx_engine.prompt_builder render failed (exit $RENDER_RC): $(cat "$RENDER_ERR")"
fi
if grep -q 'scripts/lib/code-plane-pr.sh' "$RENDER_OUT"; then
  _pass "the rendered executor prompt names scripts/lib/code-plane-pr.sh"
else
  _fail "the rendered executor prompt does not mention scripts/lib/code-plane-pr.sh"
fi
if grep -q '_resolve_code_repo' "$RENDER_OUT"; then
  _pass "the rendered executor prompt names _resolve_code_repo"
else
  _fail "the rendered executor prompt does not mention _resolve_code_repo"
fi
if grep -q 'gh pr create' "$REPO_ROOT/fx_engine/spawn_templates/executor.tmpl"; then
  _pass "executor.tmpl's step 5 names an actual gh pr create invocation"
else
  _fail "executor.tmpl does not contain a gh pr create invocation"
fi
if grep -q 'code-plane-pr.sh' "$REPO_ROOT/.claude/agents/executor.md"; then
  _pass ".claude/agents/executor.md points at the helper"
else
  _fail ".claude/agents/executor.md does not mention code-plane-pr.sh"
fi
if grep -q 'commit-tree' "$REPO_ROOT/fx_engine/spawn_templates/executor.tmpl"; then
  _fail "executor.tmpl restates the commit-tree recipe instead of pointing at the helper"
else
  _pass "executor.tmpl does not restate commit-tree — the discipline lives in the script"
fi
if grep -q 'commit-tree' "$REPO_ROOT/.claude/agents/executor.md"; then
  _fail ".claude/agents/executor.md restates the commit-tree recipe instead of pointing at the helper"
else
  _pass ".claude/agents/executor.md does not restate commit-tree — the discipline lives in the script"
fi

# ── Case: worktree registry records the code-plane branch (item 14) ──────────
echo ""
echo "=== Case: worktree registry records the code-plane branch alongside the worktree's own branch ==="
REG_TEST_DIR="$(mktemp -d)"
mkdir -p "$REG_TEST_DIR/.autonomous-team" "$REG_TEST_DIR/.claude/worktrees" "$REG_TEST_DIR/archive/orphan-diffs"

(
  export _WTR_REPO_ROOT="$REG_TEST_DIR"
  # shellcheck source=scripts/lib/worktree-registry.sh
  source "$REPO_ROOT/scripts/lib/worktree-registry.sh"

  worktree_registry register \
    --id "agent-cpptest01" \
    --role executor \
    --path ".claude/worktrees/agent-cpptest01" \
    --pid "$$" \
    --discussion 2442 \
    --branch "worktree-agent-cpptest01" \
    --base main >/dev/null

  worktree_registry set-pr "agent-cpptest01" 999 "cpp-helper-fix-branch" >/dev/null
) > "$TEST_SCRATCH/registry.out" 2>&1

ENTRY_JSON="$(python3 -c "
import json
data = json.load(open('$REG_TEST_DIR/.autonomous-team/worktrees.json'))
for e in data:
    if e.get('worktree_id') == 'agent-cpptest01':
        print(json.dumps(e))
        break
" 2>"$TEST_SCRATCH/registry_read.err")"

WT_BRANCH="$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('branch',''))" "$ENTRY_JSON" 2>/dev/null)"
CP_BRANCH="$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('code_plane_branch',''))" "$ENTRY_JSON" 2>/dev/null)"
PR_NUM="$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('pr',''))" "$ENTRY_JSON" 2>/dev/null)"

if [[ -n "$ENTRY_JSON" ]]; then
  _pass "registry entry created for the fixture worktree"
else
  _fail "no registry entry found: $(cat "$TEST_SCRATCH/registry.out") $(cat "$TEST_SCRATCH/registry_read.err")"
fi
if [[ "$PR_NUM" == "999" ]]; then
  _pass "set-pr recorded the PR number"
else
  _fail "set-pr did not record pr=999, got '$PR_NUM'"
fi
if [[ "$WT_BRANCH" == "worktree-agent-cpptest01" && "$CP_BRANCH" == "cpp-helper-fix-branch" && "$WT_BRANCH" != "$CP_BRANCH" ]]; then
  _pass "registry records the worktree's own branch and the code-plane branch as distinct values"
else
  _fail "registry did not keep the two branches distinct: worktree_branch='$WT_BRANCH' code_plane_branch='$CP_BRANCH'"
fi

rm -rf "$REG_TEST_DIR"

# ── D#2498 Case: build refuses (exit 2) when --base-ref is omitted (item 1) ──
# Pre-fix, this silently defaulted base_ref to target_ref and built a commit
# (exit 0) — the two independent resolutions of the moving ref were never
# compared. Post-fix it's a usage error, named and actionable on stderr.
echo ""
echo "=== D#2498 Case: build without --base-ref exits 2, naming the flag (item 1) ==="
FX_D2498_1="$(_fixture_repo)"
BLOB_D2498_1="$(printf 'content for the required-base-ref case\n' | git -C "$FX_D2498_1" hash-object -w --stdin)"
TREE_D2498_1="$(printf '100644 blob %s\tfile.txt\n' "$BLOB_D2498_1" | git -C "$FX_D2498_1" mktree)"
COMMIT_D2498_1="$(git -C "$FX_D2498_1" commit-tree "$TREE_D2498_1" -m "d2498 item1 target")"
LOCAL_D2498_1="$TEST_SCRATCH/d2498-1-edit.txt"
printf 'edited\n' > "$LOCAL_D2498_1"

OUT_D2498_1="$(cd "$FX_D2498_1" && code_plane_pr build --target-ref "$COMMIT_D2498_1" \
  --branch test-branch --message "no base-ref" "file.txt=$LOCAL_D2498_1" 2>"$TEST_SCRATCH/d2498-1.err")"
RC_D2498_1=$?
if [[ "$RC_D2498_1" -eq 2 ]]; then
  _pass "D#2498: build without --base-ref exits 2"
else
  _fail "D#2498: expected exit 2 without --base-ref, got $RC_D2498_1 (stdout='$OUT_D2498_1')"
fi
if [[ -z "$OUT_D2498_1" ]]; then
  _pass "D#2498: build prints no commit sha without --base-ref"
else
  _fail "D#2498: expected empty stdout without --base-ref, got '$OUT_D2498_1'"
fi
if grep -q -- '--base-ref' "$TEST_SCRATCH/d2498-1.err"; then
  _pass "D#2498: build's stderr names --base-ref when omitted"
else
  _fail "D#2498: build's stderr does not name --base-ref: $(cat "$TEST_SCRATCH/d2498-1.err")"
fi
rm -rf "$FX_D2498_1"

# ── D#2498 Case: extract emits the resolved sha on stderr (item 2) ───────────
# stdout must stay byte-for-byte the directory path alone — the resolved
# identity goes out on stderr, never blended into stdout's contract and
# never written into the extracted tree itself.
echo ""
echo "=== D#2498 Case: extract emits the resolved sha on stderr (item 2) ==="
FX_D2498_2="$(_fixture_repo)"
BLOB_D2498_2="$(printf 'extract case content\n' | git -C "$FX_D2498_2" hash-object -w --stdin)"
TREE_D2498_2="$(printf '100644 blob %s\tfile.txt\n' "$BLOB_D2498_2" | git -C "$FX_D2498_2" mktree)"
COMMIT_D2498_2="$(git -C "$FX_D2498_2" commit-tree "$TREE_D2498_2" -m "d2498 item2 target")"

RAW_STDOUT_D2498_2="$TEST_SCRATCH/d2498-2.out"
(cd "$FX_D2498_2" && code_plane_pr extract --ref "$COMMIT_D2498_2" >"$RAW_STDOUT_D2498_2" 2>"$TEST_SCRATCH/d2498-2.err")
RC_D2498_2=$?
DIR_D2498_2="$(cat "$RAW_STDOUT_D2498_2")"

if [[ "$RC_D2498_2" -eq 0 && -n "$DIR_D2498_2" && -d "$DIR_D2498_2" ]]; then
  _pass "D#2498: extract succeeds and prints a directory"
else
  _fail "D#2498: extract failed: rc=$RC_D2498_2 dir='$DIR_D2498_2'"
fi
LINE_COUNT_D2498_2="$(wc -l < "$RAW_STDOUT_D2498_2")"
if [[ "$LINE_COUNT_D2498_2" -eq 1 ]]; then
  _pass "D#2498: extract's stdout is exactly one line — unchanged from current behaviour"
else
  _fail "D#2498: extract's stdout is not exactly one line ($LINE_COUNT_D2498_2 lines): $(cat "$RAW_STDOUT_D2498_2")"
fi
RESOLVED_SHA_D2498_2="$(git -C "$FX_D2498_2" rev-parse "$COMMIT_D2498_2^{commit}")"
if [[ "$RESOLVED_SHA_D2498_2" =~ ^[0-9a-f]{40}$ ]] && grep -qE "\b$RESOLVED_SHA_D2498_2\b" "$TEST_SCRATCH/d2498-2.err"; then
  _pass "D#2498: extract's stderr contains the resolved 40-char sha, equal to git rev-parse"
else
  _fail "D#2498: extract's stderr does not contain the resolved sha $RESOLVED_SHA_D2498_2: $(cat "$TEST_SCRATCH/d2498-2.err")"
fi
rm -rf "$DIR_D2498_2"

# A replace ref changes nothing: extract gives the files of the commit named.
BLOB_REPL="$(printf 'replacement content\n' | git -C "$FX_D2498_2" hash-object -w --stdin)"
TREE_REPL="$(printf '100644 blob %s\tfile.txt\n' "$BLOB_REPL" | git -C "$FX_D2498_2" mktree)"
git -C "$FX_D2498_2" replace "$COMMIT_D2498_2" "$(git -C "$FX_D2498_2" commit-tree "$TREE_REPL" -m replacement)"
DIR_REPL="$(cd "$FX_D2498_2" && code_plane_pr extract --ref "$COMMIT_D2498_2" 2>/dev/null)"
if [[ "$(cat "$DIR_REPL/file.txt" 2>/dev/null)" == "extract case content" ]]; then
  _pass "extract ignores a replace ref"
else
  _fail "extract followed a replace ref: '$(cat "$DIR_REPL/file.txt" 2>/dev/null)'"
fi
rm -rf "$DIR_REPL" "$FX_D2498_2"

# ── D#2498 Case: the moving-ref sequence, end to end (item 3, binding) ───────
# extract at commit A; the ref advances to commit B, moving the exact path
# the caller is about to write, out from under them. Two sub-cases share this
# fixture:
#   3a. the historical failure mode — omitting --base-ref in this exact
#       scenario. Pre-fix this silently defaults base_ref=target_ref (B),
#       the divergence check never runs, and the caller's edit lands on top
#       of B's change as if nothing happened: exit 0, a commit is built, and
#       it carries neither A's nor B's content faithfully at that path —
#       exactly the "hash values matching neither old nor current content"
#       damage PR #103 shipped. Post-fix it's the required-flag usage error.
#   3b. the literal moving-ref call — the caller does the right thing and
#       passes the correct --base-ref (A, captured from extract's own
#       stderr) against the now-moved target (B). This must be caught.
echo ""
echo "=== D#2498 Case: moving-ref sequence end to end (item 3) ==="
FX_D2498_3="$(_fixture_repo)"
BLOB_D2498_3A="$(printf 'shared content at commit A\n' | git -C "$FX_D2498_3" hash-object -w --stdin)"
TREE_D2498_3A="$(printf '100644 blob %s\tshared.txt\n' "$BLOB_D2498_3A" | git -C "$FX_D2498_3" mktree)"
COMMIT_D2498_3A="$(git -C "$FX_D2498_3" commit-tree "$TREE_D2498_3A" -m "d2498 item3 commit A")"

RAW_STDOUT_D2498_3="$TEST_SCRATCH/d2498-3-extract.out"
(cd "$FX_D2498_3" && code_plane_pr extract --ref "$COMMIT_D2498_3A" >"$RAW_STDOUT_D2498_3" 2>"$TEST_SCRATCH/d2498-3-extract.err")
DIR_D2498_3A="$(cat "$RAW_STDOUT_D2498_3")"
BASE_SHA_D2498_3="$(grep -oE '[0-9a-f]{40}' "$TEST_SCRATCH/d2498-3-extract.err" | tail -1)"

# the ref advances to commit B while the caller is still editing — shared.txt
# moves out from under them, independently of anything the caller does.
BLOB_D2498_3B="$(printf 'shared content at commit B — moved on the code plane\n' | git -C "$FX_D2498_3" hash-object -w --stdin)"
TREE_D2498_3B="$(printf '100644 blob %s\tshared.txt\n' "$BLOB_D2498_3B" | git -C "$FX_D2498_3" mktree)"
COMMIT_D2498_3B="$(git -C "$FX_D2498_3" commit-tree "$TREE_D2498_3B" -p "$COMMIT_D2498_3A" -m "d2498 item3 commit B")"

LOCAL_EDIT_D2498_3="$TEST_SCRATCH/d2498-3-local-edit.txt"
printf "the caller's own edit, drafted against commit A, unaware of B\n" > "$LOCAL_EDIT_D2498_3"

# 3a
OUT_D2498_3A="$(cd "$FX_D2498_3" && code_plane_pr build --target-ref "$COMMIT_D2498_3B" \
  --branch test-branch --message "moving ref, omitted base-ref" \
  "shared.txt=$LOCAL_EDIT_D2498_3" 2>"$TEST_SCRATCH/d2498-3a.err")"
RC_D2498_3A=$?
if [[ "$RC_D2498_3A" -eq 2 ]]; then
  _pass "D#2498: build refuses (exit 2) a moving-ref call that omits --base-ref"
else
  _fail "D#2498: expected exit 2 omitting --base-ref in the moving-ref case, got $RC_D2498_3A (stdout='$OUT_D2498_3A')"
fi

# 3b — the literal item-3 call
if [[ "$BASE_SHA_D2498_3" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "D#2498: captured a 40-char base sha from extract's stderr to feed into build"
else
  _fail "D#2498: could not capture a base sha from extract's stderr: $(cat "$TEST_SCRATCH/d2498-3-extract.err")"
fi
OUT_D2498_3B="$(cd "$FX_D2498_3" && code_plane_pr build --target-ref "$COMMIT_D2498_3B" --base-ref "$BASE_SHA_D2498_3" \
  --branch test-branch --message "moving ref, explicit base-ref" \
  "shared.txt=$LOCAL_EDIT_D2498_3" 2>"$TEST_SCRATCH/d2498-3b.err")"
RC_D2498_3B=$?
if [[ "$RC_D2498_3B" -eq 3 ]]; then
  _pass "D#2498: build refuses (exit 3) when the target moved past the caller's base-ref"
else
  _fail "D#2498: expected exit 3 on the moving-ref divergence, got $RC_D2498_3B (stdout='$OUT_D2498_3B')"
fi
if [[ -z "$OUT_D2498_3B" ]]; then
  _pass "D#2498: build prints no commit sha on the moving-ref divergence"
else
  _fail "D#2498: expected empty stdout on moving-ref divergence, got '$OUT_D2498_3B'"
fi
if grep -q "shared.txt" "$TEST_SCRATCH/d2498-3b.err"; then
  _pass "D#2498: build's stderr names the diverged path in the moving-ref case"
else
  _fail "D#2498: build's stderr does not name the diverged path: $(cat "$TEST_SCRATCH/d2498-3b.err")"
fi
rm -rf "$DIR_D2498_3A" "$FX_D2498_3"

# ── D#2498 Case: regressions (item 9) ─────────────────────────────────────────
# An invocation that passes --base-ref equal to --target-ref — the genuine
# no-gap case — must stay able to say so explicitly and succeed.
echo ""
echo "=== D#2498 Case: --base-ref equal to --target-ref still succeeds (item 9) ==="
FX_D2498_9="$(_fixture_repo)"
BLOB_D2498_9="$(printf 'no-gap case content\n' | git -C "$FX_D2498_9" hash-object -w --stdin)"
TREE_D2498_9="$(printf '100644 blob %s\tfile.txt\n' "$BLOB_D2498_9" | git -C "$FX_D2498_9" mktree)"
COMMIT_D2498_9="$(git -C "$FX_D2498_9" commit-tree "$TREE_D2498_9" -m "d2498 item9 target")"
LOCAL_D2498_9="$TEST_SCRATCH/d2498-9-edit.txt"
printf 'edited with no gap\n' > "$LOCAL_D2498_9"

OUT_D2498_9="$(cd "$FX_D2498_9" && code_plane_pr build --target-ref "$COMMIT_D2498_9" --base-ref "$COMMIT_D2498_9" \
  --branch test-branch --message "no-gap case" "file.txt=$LOCAL_D2498_9" 2>"$TEST_SCRATCH/d2498-9.err")"
RC_D2498_9=$?
if [[ "$RC_D2498_9" -eq 0 && "$OUT_D2498_9" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "D#2498: --base-ref equal to --target-ref still succeeds"
else
  _fail "D#2498: --base-ref equal to --target-ref failed, got rc=$RC_D2498_9 (stdout='$OUT_D2498_9'): $(cat "$TEST_SCRATCH/d2498-9.err")"
fi
rm -rf "$FX_D2498_9"

# ── D#2578 fixture helpers: derived-files regeneration ───────────────────────
# These build small, hermetic repos containing REAL derived-file infra
# (copied from this checkout's own working tree — never generated ad hoc),
# so the cases below exercise the helper's actual regeneration/guard logic
# rather than a parallel reimplementation of it.

_d2578_stage_and_commit() {
  # _d2578_stage_and_commit <dir> <message> <relpath...>
  local dir="$1" message="$2"; shift 2
  local idx="$TEST_SCRATCH/d2578-idx-$RANDOM-$RANDOM"
  local f blob
  for f in "$@"; do
    blob="$(git -C "$dir" hash-object -w "$dir/$f")"
    GIT_INDEX_FILE="$idx" git -C "$dir" update-index --add --cacheinfo "100644,$blob,$f"
  done
  local tree
  tree="$(GIT_INDEX_FILE="$idx" git -C "$dir" write-tree)"
  git -C "$dir" commit-tree "$tree" -m "$message"
}

RUFF_ON_PATH=true
if ! command -v ruff >/dev/null 2>&1; then
  RUFF_ON_PATH=false
fi
if $RUFF_ON_PATH; then
  RUFF_HOST_VERSION="$(ruff --version | awk '{print $2}')"
  RUFF_BASELINE_VERSION="$(grep -m1 '^# ruff-version:' "$REPO_ROOT/scripts/ruff-known-findings.txt" | sed 's/^# ruff-version: *//')"
  if [[ "$RUFF_HOST_VERSION" != "$RUFF_BASELINE_VERSION" ]]; then
    RUFF_ON_PATH=false
  fi
fi

# ── Case: manifest regeneration (item 3) ──────────────────────────────────────
echo ""
echo "=== D#2578 Case: build regenerates engine/manifest.json for a manifest-scoped write (item 3) ==="
FX_MANIFEST="$(_fixture_repo)"
mkdir -p "$FX_MANIFEST/scripts/engine-sync" "$FX_MANIFEST/scripts/lib" "$FX_MANIFEST/engine"
cp "$REPO_ROOT/scripts/engine-sync/manifest.py" "$FX_MANIFEST/scripts/engine-sync/manifest.py"
cp "$REPO_ROOT/scripts/engine-sync/allowlist.txt" "$FX_MANIFEST/scripts/engine-sync/allowlist.txt"
cp "$REPO_ROOT/engine/VERSION" "$FX_MANIFEST/engine/VERSION"
printf '#!/usr/bin/env bash\necho existing\n' > "$FX_MANIFEST/scripts/lib/existing.sh"
# Generate the manifest for the base tree FIRST (as if a prior commit had
# already regenerated it), so the base tree starts clean.
python3 "$FX_MANIFEST/scripts/engine-sync/manifest.py" generate >/dev/null
COMMIT_MANIFEST_BASE="$(_d2578_stage_and_commit "$FX_MANIFEST" "base, manifest already clean" \
  scripts/engine-sync/manifest.py scripts/engine-sync/allowlist.txt engine/VERSION \
  scripts/lib/existing.sh engine/manifest.json)"

LOCAL_NEWTHING="$TEST_SCRATCH/d2578-newthing.sh"
printf '#!/usr/bin/env bash\necho new\n' > "$LOCAL_NEWTHING"
OUT_MANIFEST="$(cd "$FX_MANIFEST" && code_plane_pr build --target-ref "$COMMIT_MANIFEST_BASE" --base-ref "$COMMIT_MANIFEST_BASE" \
  --branch test --message "add newthing" "scripts/lib/newthing.sh=$LOCAL_NEWTHING" 2>"$TEST_SCRATCH/d2578-manifest.err")"
RC_MANIFEST=$?

if [[ "$RC_MANIFEST" -eq 0 && "$OUT_MANIFEST" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "item3: build exits 0 and prints a commit sha for a manifest-scoped write"
else
  _fail "item3: expected exit 0 with a commit sha, got rc=$RC_MANIFEST stdout='$OUT_MANIFEST': $(cat "$TEST_SCRATCH/d2578-manifest.err")"
fi
if grep -qE '^code-plane-pr\.sh: build: regenerated engine/manifest\.json' "$TEST_SCRATCH/d2578-manifest.err" \
   && grep -q "scripts/lib/newthing.sh" "$TEST_SCRATCH/d2578-manifest.err"; then
  _pass "item3: stderr names engine/manifest.json as regenerated and names the triggering path"
else
  _fail "item3: stderr missing the expected regenerated-manifest line: $(cat "$TEST_SCRATCH/d2578-manifest.err")"
fi
if [[ "$RC_MANIFEST" -eq 0 ]]; then
  BUILT_MANIFEST="$TEST_SCRATCH/d2578-built-manifest.json"
  git -C "$FX_MANIFEST" show "$OUT_MANIFEST:engine/manifest.json" > "$BUILT_MANIFEST" 2>/dev/null
  REGEN_DIR="$(cd "$FX_MANIFEST" && code_plane_pr extract --ref "$OUT_MANIFEST" 2>/dev/null)"
  python3 "$REGEN_DIR/scripts/engine-sync/manifest.py" generate >/dev/null
  if cmp -s "$BUILT_MANIFEST" "$REGEN_DIR/engine/manifest.json"; then
    _pass "item3: built manifest.json is byte-identical to regenerating it fresh against the built commit's own tree"
  else
    _fail "item3: built manifest.json does not match a fresh regeneration of the built commit's tree"
  fi
  rm -rf "$REGEN_DIR"
  CHANGED_MANIFEST="$(git -C "$FX_MANIFEST" diff --name-only "$COMMIT_MANIFEST_BASE" "$OUT_MANIFEST" | sort -u)"
  EXPECTED_MANIFEST="$(printf '%s\n' engine/manifest.json scripts/lib/newthing.sh | sort -u)"
  if [[ "$CHANGED_MANIFEST" == "$EXPECTED_MANIFEST" ]]; then
    _pass "item3: changed-path set is exactly the requested path plus engine/manifest.json"
  else
    _fail "item3: changed-path set was '$CHANGED_MANIFEST', expected '$EXPECTED_MANIFEST'"
  fi
fi

# ── Case: bounded regeneration refuses on out-of-scope drift (item 4) ────────
echo ""
echo "=== D#2578 Case: bounded regeneration refuses when the target's own manifest is already stale (item 4) ==="
FX_BOUNDED="$(_fixture_repo)"
mkdir -p "$FX_BOUNDED/scripts/engine-sync" "$FX_BOUNDED/scripts/lib" "$FX_BOUNDED/engine"
cp "$REPO_ROOT/scripts/engine-sync/manifest.py" "$FX_BOUNDED/scripts/engine-sync/manifest.py"
cp "$REPO_ROOT/scripts/engine-sync/allowlist.txt" "$FX_BOUNDED/scripts/engine-sync/allowlist.txt"
cp "$REPO_ROOT/engine/VERSION" "$FX_BOUNDED/engine/VERSION"
printf '#!/usr/bin/env bash\necho existing\n' > "$FX_BOUNDED/scripts/lib/existing.sh"
python3 "$FX_BOUNDED/scripts/engine-sync/manifest.py" generate >/dev/null
# Drift existing.sh AFTER generating the manifest -- a path the caller below
# never writes, matching D#2578's "target's own manifest is already stale
# for a path the caller did not write" scenario.
printf '#!/usr/bin/env bash\necho existing, drifted unrelated to this change\n' > "$FX_BOUNDED/scripts/lib/existing.sh"
COMMIT_BOUNDED_BASE="$(_d2578_stage_and_commit "$FX_BOUNDED" "existing.sh drifted vs its own pin" \
  scripts/engine-sync/manifest.py scripts/engine-sync/allowlist.txt engine/VERSION \
  scripts/lib/existing.sh engine/manifest.json)"

LOCAL_BOUNDED_NEW="$TEST_SCRATCH/d2578-bounded-newthing.sh"
printf '#!/usr/bin/env bash\necho new\n' > "$LOCAL_BOUNDED_NEW"
OUT_BOUNDED="$(cd "$FX_BOUNDED" && code_plane_pr build --target-ref "$COMMIT_BOUNDED_BASE" --base-ref "$COMMIT_BOUNDED_BASE" \
  --branch test --message "add newthing" "scripts/lib/newthing.sh=$LOCAL_BOUNDED_NEW" 2>"$TEST_SCRATCH/d2578-bounded.err")"
RC_BOUNDED=$?

if [[ "$RC_BOUNDED" -eq 5 ]]; then
  _pass "item4: build exits 5 when the target's own manifest is already stale for an unwritten path"
else
  _fail "item4: expected exit 5, got $RC_BOUNDED (stdout='$OUT_BOUNDED')"
fi
if [[ -z "$OUT_BOUNDED" ]]; then
  _pass "item4: build prints no commit sha on the bounded-regeneration refusal"
else
  _fail "item4: expected empty stdout, got '$OUT_BOUNDED'"
fi
if grep -q "scripts/lib/existing.sh" "$TEST_SCRATCH/d2578-bounded.err"; then
  _pass "item4: stderr names the out-of-scope drifted path"
else
  _fail "item4: stderr does not name scripts/lib/existing.sh: $(cat "$TEST_SCRATCH/d2578-bounded.err")"
fi

# ── Case: agents/ mirror regeneration (item 5) ────────────────────────────────
echo ""
echo "=== D#2578 Case: build regenerates the agents/ mirror for a written .claude/agents/*.md (item 5) ==="
FX_AGENTS="$(_fixture_repo)"
mkdir -p "$FX_AGENTS/scripts/lib" "$FX_AGENTS/.claude/agents" "$FX_AGENTS/agents"
cp "$REPO_ROOT/scripts/lib/agents-plugin-mirror.sh" "$FX_AGENTS/scripts/lib/agents-plugin-mirror.sh"
printf 'You ONLY interact with autonomous-agent-7/fulcrumaxe.\n' > "$FX_AGENTS/.claude/agents/roleA.md"
printf 'STALE OLD MIRROR CONTENT\n' > "$FX_AGENTS/agents/roleA.md"
COMMIT_AGENTS_BASE="$(_d2578_stage_and_commit "$FX_AGENTS" "base with a stale agents/ mirror" \
  scripts/lib/agents-plugin-mirror.sh .claude/agents/roleA.md agents/roleA.md)"

LOCAL_NEW_ROLE="$TEST_SCRATCH/d2578-roleA-new.md"
printf 'You ONLY interact with autonomous-agent-7/fulcrumaxe.\nAlso: gh issue view 5 --repo autonomous-agent-7/fulcrumaxe\n' > "$LOCAL_NEW_ROLE"
OUT_AGENTS="$(cd "$FX_AGENTS" && code_plane_pr build --target-ref "$COMMIT_AGENTS_BASE" --base-ref "$COMMIT_AGENTS_BASE" \
  --branch test --message "edit roleA" ".claude/agents/roleA.md=$LOCAL_NEW_ROLE" 2>"$TEST_SCRATCH/d2578-agents.err")"
RC_AGENTS=$?

if [[ "$RC_AGENTS" -eq 0 ]]; then
  _pass "item5: build exits 0 for a written .claude/agents/*.md path"
else
  _fail "item5: expected exit 0, got $RC_AGENTS: $(cat "$TEST_SCRATCH/d2578-agents.err")"
fi
if grep -q "regenerated agents/roleA.md" "$TEST_SCRATCH/d2578-agents.err"; then
  _pass "item5: stderr names agents/roleA.md as regenerated"
else
  _fail "item5: stderr does not name agents/roleA.md as regenerated: $(cat "$TEST_SCRATCH/d2578-agents.err")"
fi
if [[ "$RC_AGENTS" -eq 0 ]]; then
  EXPECTED_AGENTS="$(bash "$REPO_ROOT/scripts/lib/agents-plugin-mirror.sh" "$LOCAL_NEW_ROLE")"
  ACTUAL_AGENTS="$(git -C "$FX_AGENTS" show "$OUT_AGENTS:agents/roleA.md" 2>/dev/null)"
  if [[ "$ACTUAL_AGENTS" == "$EXPECTED_AGENTS" ]]; then
    _pass "item5: built agents/roleA.md equals agents-plugin-mirror.sh run on the new source"
  else
    _fail "item5: built agents/roleA.md does not match the expected mirror output"
  fi
fi

# ── Case: commands/ mirror regeneration (item 6) ──────────────────────────────
echo ""
echo "=== D#2578 Case: build regenerates the commands/ mirror as a byte copy (item 6) ==="
FX_COMMANDS="$(_fixture_repo)"
mkdir -p "$FX_COMMANDS/.claude/commands" "$FX_COMMANDS/commands"
printf 'command body\n' > "$FX_COMMANDS/.claude/commands/cmdA.md"
cp "$FX_COMMANDS/.claude/commands/cmdA.md" "$FX_COMMANDS/commands/cmdA.md"
COMMIT_COMMANDS_BASE="$(_d2578_stage_and_commit "$FX_COMMANDS" "base with matching commands/ mirror" \
  .claude/commands/cmdA.md commands/cmdA.md)"

LOCAL_NEW_CMD="$TEST_SCRATCH/d2578-cmdA-new.md"
printf 'command body v2\n' > "$LOCAL_NEW_CMD"
OUT_COMMANDS="$(cd "$FX_COMMANDS" && code_plane_pr build --target-ref "$COMMIT_COMMANDS_BASE" --base-ref "$COMMIT_COMMANDS_BASE" \
  --branch test --message "edit cmdA" ".claude/commands/cmdA.md=$LOCAL_NEW_CMD" 2>"$TEST_SCRATCH/d2578-commands.err")"
RC_COMMANDS=$?

if [[ "$RC_COMMANDS" -eq 0 ]]; then
  _pass "item6: build exits 0 for a written .claude/commands/*.md path"
else
  _fail "item6: expected exit 0, got $RC_COMMANDS: $(cat "$TEST_SCRATCH/d2578-commands.err")"
fi
if [[ "$RC_COMMANDS" -eq 0 ]]; then
  ACTUAL_COMMANDS="$(git -C "$FX_COMMANDS" show "$OUT_COMMANDS:commands/cmdA.md" 2>/dev/null)"
  if [[ "$ACTUAL_COMMANDS" == "command body v2" ]]; then
    _pass "item6: built commands/cmdA.md is a byte copy of the new .claude/commands/cmdA.md"
  else
    _fail "item6: built commands/cmdA.md = '$ACTUAL_COMMANDS', expected 'command body v2'"
  fi
fi

# ── Case: allowlisted twin is left untouched (item 7) ─────────────────────────
echo ""
echo "=== D#2578 Case: an allowlisted twin pair is not regenerated even though its source changes (item 7) ==="
FX_ALLOWLIST="$(_fixture_repo)"
mkdir -p "$FX_ALLOWLIST/scripts/lib" "$FX_ALLOWLIST/scripts/ci" "$FX_ALLOWLIST/.claude/agents" "$FX_ALLOWLIST/agents"
cp "$REPO_ROOT/scripts/lib/agents-plugin-mirror.sh" "$FX_ALLOWLIST/scripts/lib/agents-plugin-mirror.sh"
printf '{"entries": [{"pair": "agents:stable.md", "date": "2026-09-19", "reason": "deliberate allowlisted variant for test"}]}' \
  > "$FX_ALLOWLIST/scripts/ci/twin-divergence-allowlist.json"
printf 'ORIGINAL AGENT CARD FOR STABLE\n' > "$FX_ALLOWLIST/.claude/agents/stable.md"
printf 'DELIBERATELY DIFFERENT MIRROR CONTENT\n' > "$FX_ALLOWLIST/agents/stable.md"
COMMIT_ALLOWLIST_BASE="$(_d2578_stage_and_commit "$FX_ALLOWLIST" "base with an allowlisted deliberate variant" \
  scripts/lib/agents-plugin-mirror.sh scripts/ci/twin-divergence-allowlist.json \
  .claude/agents/stable.md agents/stable.md)"

LOCAL_NEW_STABLE="$TEST_SCRATCH/d2578-stable-new.md"
printf 'CHANGED STABLE CONTENT — should NOT be regenerated\n' > "$LOCAL_NEW_STABLE"
OUT_ALLOWLIST="$(cd "$FX_ALLOWLIST" && code_plane_pr build --target-ref "$COMMIT_ALLOWLIST_BASE" --base-ref "$COMMIT_ALLOWLIST_BASE" \
  --branch test --message "edit stable" ".claude/agents/stable.md=$LOCAL_NEW_STABLE" 2>"$TEST_SCRATCH/d2578-allowlist.err")"
RC_ALLOWLIST=$?

if [[ "$RC_ALLOWLIST" -eq 0 ]]; then
  _pass "item7: build exits 0 when the only affected mirror is allowlisted"
else
  _fail "item7: expected exit 0, got $RC_ALLOWLIST: $(cat "$TEST_SCRATCH/d2578-allowlist.err")"
fi
if [[ "$RC_ALLOWLIST" -eq 0 ]]; then
  ORIG_STABLE_BLOB="$(git -C "$FX_ALLOWLIST" rev-parse "$COMMIT_ALLOWLIST_BASE:agents/stable.md" 2>/dev/null)"
  BUILT_STABLE_BLOB="$(git -C "$FX_ALLOWLIST" rev-parse "$OUT_ALLOWLIST:agents/stable.md" 2>/dev/null)"
  if [[ -n "$ORIG_STABLE_BLOB" && "$ORIG_STABLE_BLOB" == "$BUILT_STABLE_BLOB" ]]; then
    _pass "item7: agents/stable.md's blob is unchanged (allowlisted, not regenerated)"
  else
    _fail "item7: agents/stable.md blob changed despite being allowlisted"
  fi
fi
if grep -qi "allowlisted" "$TEST_SCRATCH/d2578-allowlist.err"; then
  _pass "item7: stderr names the allowlisted pair"
else
  _fail "item7: stderr does not mention the allowlisted pair: $(cat "$TEST_SCRATCH/d2578-allowlist.err")"
fi

# ── Case: ruff refusal on baseline over-allowance (item 8) ────────────────────
echo ""
echo "=== D#2578 Case: ruff-ratchet refusal when a baselined finding no longer reproduces (item 8) ==="
if ! $RUFF_ON_PATH; then
  echo "SKIP: item8 — ruff is absent from PATH, or its version does not match scripts/ruff-known-findings.txt's baseline; cannot exercise the real ruff refusal path on this host"
else
  FX_RUFF="$(_fixture_repo)"
  mkdir -p "$FX_RUFF/scripts/ci" "$FX_RUFF/fx_engine" "$FX_RUFF/tests" "$FX_RUFF/scripts"
  cp "$REPO_ROOT/scripts/ci/ruff-ratchet.py" "$FX_RUFF/scripts/ci/ruff-ratchet.py"
  cp "$REPO_ROOT/ruff.toml" "$FX_RUFF/ruff.toml"
  : > "$FX_RUFF/fx_engine/__init__.py"
  : > "$FX_RUFF/tests/__init__.py"
  printf '"""Fixture file - clean."""\n\n\ndef noop() -> None:\n    return None\n' > "$FX_RUFF/scripts/fixture_lint_target.py"
  BASELINE_LINE_8=$'scripts/fixture_lint_target.py\tF401\t1\t`os` imported but unused'
  {
    printf '# RUFF-RATCHET-V1\n#\n# ruff-version: %s\n' "$RUFF_HOST_VERSION"
    printf '# scope: fx_engine/ tests/ scripts/ (must match Makefile'"'"'s `lint` target)\n#\n'
    printf '%s\n' "$BASELINE_LINE_8"
  } > "$FX_RUFF/scripts/ruff-known-findings.txt"
  COMMIT_RUFF_BASE="$(_d2578_stage_and_commit "$FX_RUFF" "base with a stale ruff baseline over-allowance" \
    scripts/ci/ruff-ratchet.py ruff.toml fx_engine/__init__.py tests/__init__.py \
    scripts/fixture_lint_target.py scripts/ruff-known-findings.txt)"

  LOCAL_UNRELATED_8="$TEST_SCRATCH/d2578-ruff-unrelated.sh"
  printf 'echo unrelated\n' > "$LOCAL_UNRELATED_8"
  OUT_RUFF="$(cd "$FX_RUFF" && code_plane_pr build --target-ref "$COMMIT_RUFF_BASE" --base-ref "$COMMIT_RUFF_BASE" \
    --branch test --message "unrelated change" "scripts/unrelated.sh=$LOCAL_UNRELATED_8" 2>"$TEST_SCRATCH/d2578-ruff.err")"
  RC_RUFF=$?

  if [[ "$RC_RUFF" -eq 5 && -z "$OUT_RUFF" ]]; then
    _pass "item8: build exits 5 with no sha when a baselined ruff finding no longer reproduces"
  else
    _fail "item8: expected exit 5 with no sha, got rc=$RC_RUFF stdout='$OUT_RUFF'"
  fi
  if grep -qF "$BASELINE_LINE_8" "$TEST_SCRATCH/d2578-ruff.err" && grep -q "delete this line" "$TEST_SCRATCH/d2578-ruff.err"; then
    _pass "item8: stderr contains the verbatim baseline line followed by 'delete this line'"
  else
    _fail "item8: stderr missing the verbatim baseline line or 'delete this line': $(cat "$TEST_SCRATCH/d2578-ruff.err")"
  fi
  if ! grep -q "^scripts/ruff-known-findings.txt$" <(git -C "$FX_RUFF" diff --name-only "$COMMIT_RUFF_BASE" 2>/dev/null); then
    _pass "item8: scripts/ruff-known-findings.txt is not touched by the refusal"
  fi
fi

# ── Case: ruff unavailable is a WARN, not a refusal (item 9) ──────────────────
echo ""
echo "=== D#2578 Case: ruff absent from PATH is a WARN, not a refusal (item 9) ==="
FX_RUFF9="$(_fixture_repo)"
mkdir -p "$FX_RUFF9/scripts/ci" "$FX_RUFF9/fx_engine" "$FX_RUFF9/tests" "$FX_RUFF9/scripts"
cp "$REPO_ROOT/scripts/ci/ruff-ratchet.py" "$FX_RUFF9/scripts/ci/ruff-ratchet.py"
cp "$REPO_ROOT/ruff.toml" "$FX_RUFF9/ruff.toml"
: > "$FX_RUFF9/fx_engine/__init__.py"
: > "$FX_RUFF9/tests/__init__.py"
printf '"""Fixture file - clean."""\n\n\ndef noop() -> None:\n    return None\n' > "$FX_RUFF9/scripts/fixture_lint_target.py"
{
  printf '# RUFF-RATCHET-V1\n#\n# ruff-version: 999.999.999\n'
  printf '# scope: fx_engine/ tests/ scripts/ (must match Makefile'"'"'s `lint` target)\n#\n'
} > "$FX_RUFF9/scripts/ruff-known-findings.txt"
COMMIT_RUFF9_BASE="$(_d2578_stage_and_commit "$FX_RUFF9" "base, ruff baseline present but irrelevant to this case" \
  scripts/ci/ruff-ratchet.py ruff.toml fx_engine/__init__.py tests/__init__.py \
  scripts/fixture_lint_target.py scripts/ruff-known-findings.txt)"

NOPATH_9=""
IFS=':' read -ra _D2578_PDIRS <<<"$PATH"
for _d2578_dir in "${_D2578_PDIRS[@]}"; do
  [[ -x "$_d2578_dir/ruff" ]] && continue
  NOPATH_9="${NOPATH_9:+$NOPATH_9:}$_d2578_dir"
done
LOCAL_UNRELATED_9="$TEST_SCRATCH/d2578-ruff9-unrelated.sh"
printf 'echo unrelated\n' > "$LOCAL_UNRELATED_9"
OUT_RUFF9="$(cd "$FX_RUFF9" && PATH="$NOPATH_9" code_plane_pr build --target-ref "$COMMIT_RUFF9_BASE" --base-ref "$COMMIT_RUFF9_BASE" \
  --branch test --message "unrelated change" "scripts/unrelated9.sh=$LOCAL_UNRELATED_9" 2>"$TEST_SCRATCH/d2578-ruff9.err")"
RC_RUFF9=$?

if [[ "$RC_RUFF9" -eq 0 ]]; then
  _pass "item9: build exits 0 when ruff is absent from PATH"
else
  _fail "item9: expected exit 0 with ruff absent, got $RC_RUFF9: $(cat "$TEST_SCRATCH/d2578-ruff9.err")"
fi
if grep -q "WARN" "$TEST_SCRATCH/d2578-ruff9.err" && grep -q "ruff-ratchet" "$TEST_SCRATCH/d2578-ruff9.err"; then
  _pass "item9: stderr contains WARN and names ruff-ratchet"
else
  _fail "item9: stderr missing WARN/ruff-ratchet: $(cat "$TEST_SCRATCH/d2578-ruff9.err")"
fi

# ── Case: quiet path (item 10) ─────────────────────────────────────────────────
echo ""
echo "=== D#2578 Case: a write with no derived-file source stays quiet (item 10) ==="
FX_QUIET="$(_fixture_repo)"
mkdir -p "$FX_QUIET/tests"
printf 'echo old\n' > "$FX_QUIET/tests/existing_test.sh"
COMMIT_QUIET_BASE="$(_d2578_stage_and_commit "$FX_QUIET" "base for the quiet path" tests/existing_test.sh)"

LOCAL_NEW_TEST="$TEST_SCRATCH/d2578-newtest.sh"
printf 'echo new test\n' > "$LOCAL_NEW_TEST"
OUT_QUIET="$(cd "$FX_QUIET" && code_plane_pr build --target-ref "$COMMIT_QUIET_BASE" --base-ref "$COMMIT_QUIET_BASE" \
  --branch test --message "add a test" "tests/newtest.sh=$LOCAL_NEW_TEST" 2>"$TEST_SCRATCH/d2578-quiet.err")"
RC_QUIET=$?

if [[ "$RC_QUIET" -eq 0 ]]; then
  _pass "item10: build exits 0 for a tests/-only write"
else
  _fail "item10: expected exit 0, got $RC_QUIET: $(cat "$TEST_SCRATCH/d2578-quiet.err")"
fi
if ! grep -qE 'regenerated|replaced|WARN' "$TEST_SCRATCH/d2578-quiet.err"; then
  _pass "item10: stderr contains no regenerated/replaced/WARN line"
else
  _fail "item10: stderr is not quiet: $(cat "$TEST_SCRATCH/d2578-quiet.err")"
fi
if [[ "$RC_QUIET" -eq 0 ]]; then
  CHANGED_QUIET="$(git -C "$FX_QUIET" diff --name-only "$COMMIT_QUIET_BASE" "$OUT_QUIET")"
  if [[ "$CHANGED_QUIET" == "tests/newtest.sh" ]]; then
    _pass "item10: changed-path set equals the requested set exactly"
  else
    _fail "item10: changed-path set was '$CHANGED_QUIET'"
  fi
fi

# ── Case: push re-verifies before the network call (item 11) ─────────────────
echo ""
echo "=== D#2578 Case: push refuses a guard-failing commit before any network call (item 11) ==="
if ! $RUFF_ON_PATH; then
  echo "SKIP: item11 — needs the same real-ruff fixture as item8"
else
  FX_PUSH="$(_fixture_repo)"
  mkdir -p "$FX_PUSH/scripts/ci" "$FX_PUSH/fx_engine" "$FX_PUSH/tests" "$FX_PUSH/scripts"
  cp "$REPO_ROOT/scripts/ci/ruff-ratchet.py" "$FX_PUSH/scripts/ci/ruff-ratchet.py"
  cp "$REPO_ROOT/ruff.toml" "$FX_PUSH/ruff.toml"
  : > "$FX_PUSH/fx_engine/__init__.py"
  : > "$FX_PUSH/tests/__init__.py"
  printf '"""Fixture file - clean."""\n\n\ndef noop() -> None:\n    return None\n' > "$FX_PUSH/scripts/fixture_lint_target.py"
  {
    printf '# RUFF-RATCHET-V1\n#\n# ruff-version: %s\n' "$RUFF_HOST_VERSION"
    printf '# scope: fx_engine/ tests/ scripts/ (must match Makefile'"'"'s `lint` target)\n#\n'
    printf 'scripts/fixture_lint_target.py\tF401\t1\t`os` imported but unused\n'
  } > "$FX_PUSH/scripts/ruff-known-findings.txt"
  COMMIT_PUSH="$(_d2578_stage_and_commit "$FX_PUSH" "commit whose tree fails the ruff guard" \
    scripts/ci/ruff-ratchet.py ruff.toml fx_engine/__init__.py tests/__init__.py \
    scripts/fixture_lint_target.py scripts/ruff-known-findings.txt)"

  OUT_PUSH="$(cd "$FX_PUSH" && code_plane_pr push --remote /nonexistent/path/does-not-exist --branch x --commit "$COMMIT_PUSH" 2>"$TEST_SCRATCH/d2578-push.err")"
  RC_PUSH=$?
  if [[ "$RC_PUSH" -ne 0 ]] && grep -q "push: REFUSED" "$TEST_SCRATCH/d2578-push.err"; then
    _pass "item11: push refuses a guard-failing commit and says 'push: REFUSED'"
  else
    _fail "item11: expected a 'push: REFUSED' refusal, got rc=$RC_PUSH: $(cat "$TEST_SCRATCH/d2578-push.err")"
  fi
  if ! grep -qiE "could not read from remote|does not appear to be a git repository" "$TEST_SCRATCH/d2578-push.err"; then
    _pass "item11: no git transport error leaked through — refusal happened before the network call"
  else
    _fail "item11: a git transport error appeared, meaning the refusal did not happen first: $(cat "$TEST_SCRATCH/d2578-push.err")"
  fi

  OUT_PUSH_SKIP="$(cd "$FX_PUSH" && code_plane_pr push --remote /nonexistent/path/does-not-exist --branch x --commit "$COMMIT_PUSH" --skip-guards "testing bypass" 2>"$TEST_SCRATCH/d2578-push-skip.err")"
  if grep -q 'WARN --skip-guards: testing bypass' "$TEST_SCRATCH/d2578-push-skip.err"; then
    _pass "item11: --skip-guards prints a loud WARN quoting the reason"
  else
    _fail "item11: --skip-guards did not print the expected WARN: $(cat "$TEST_SCRATCH/d2578-push-skip.err")"
  fi
  if ! grep -q "push: REFUSED" "$TEST_SCRATCH/d2578-push-skip.err"; then
    _pass "item11: --skip-guards proceeds to the transport instead of refusing"
  else
    _fail "item11: --skip-guards still refused: $(cat "$TEST_SCRATCH/d2578-push-skip.err")"
  fi

  OUT_PUSH_EMPTY="$(cd "$FX_PUSH" && code_plane_pr push --remote /nonexistent/path/does-not-exist --branch x --commit "$COMMIT_PUSH" --skip-guards "" 2>"$TEST_SCRATCH/d2578-push-empty.err")"
  RC_PUSH_EMPTY=$?
  if [[ "$RC_PUSH_EMPTY" -eq 2 ]]; then
    _pass "item11: --skip-guards with an empty reason is a usage error (exit 2)"
  else
    _fail "item11: expected exit 2 for an empty --skip-guards reason, got $RC_PUSH_EMPTY"
  fi
fi

# ── Case: containment (item 12) ────────────────────────────────────────────────
echo ""
echo "=== D#2578 Case: containment — no source/dot-source, no --write-baseline, cwd unchanged (item 12) ==="
if grep -nE '^[[:space:]]*(source|\.)[[:space:]]' "$HELPER" >/dev/null; then
  _fail "item12: helper sources a sibling file (must stay self-contained)"
else
  _pass "item12: helper contains no 'source'/'.' line (self-contained, per grep -nE)"
fi
if [[ "$(grep -c -- '--write-baseline' "$HELPER")" -eq 0 ]]; then
  _pass "item12: helper never invokes --write-baseline"
else
  _fail "item12: helper's source mentions --write-baseline"
fi

FX_CONTAIN="$(_fixture_repo)"
mkdir -p "$FX_CONTAIN/scripts/lib"
printf 'echo v1\n' > "$FX_CONTAIN/scripts/lib/thing.sh"
COMMIT_CONTAIN_BASE="$(_d2578_stage_and_commit "$FX_CONTAIN" "base for containment case" scripts/lib/thing.sh)"

CALLER_CWD="$(mktemp -d)"
CWD_LISTING_BEFORE="$(ls -A "$CALLER_CWD")"
LOCAL_CONTAIN="$TEST_SCRATCH/d2578-contain.sh"
printf 'echo v2\n' > "$LOCAL_CONTAIN"
(cd "$CALLER_CWD" && cd "$FX_CONTAIN" && code_plane_pr build --target-ref "$COMMIT_CONTAIN_BASE" --base-ref "$COMMIT_CONTAIN_BASE" \
  --branch test --message "edit thing" "scripts/lib/thing.sh=$LOCAL_CONTAIN" >/dev/null 2>&1) || true
CWD_LISTING_AFTER="$(ls -A "$CALLER_CWD")"
if [[ "$CWD_LISTING_BEFORE" == "$CWD_LISTING_AFTER" ]]; then
  _pass "item12: a directory unrelated to the fixture is untouched by the run"
else
  _fail "item12: an unrelated directory's listing changed: before='$CWD_LISTING_BEFORE' after='$CWD_LISTING_AFTER'"
fi
rm -rf "$CALLER_CWD"
rm -rf "$FX_MANIFEST" "$FX_BOUNDED" "$FX_AGENTS" "$FX_COMMANDS" "$FX_ALLOWLIST" \
       "${FX_RUFF:-}" "$FX_RUFF9" "$FX_QUIET" "${FX_PUSH:-}" "$FX_CONTAIN"

# ── D#2622 Case: a guard-clean tree passes the full run-guards.sh suite
#                (item 1) ──────────────────────────────────────────────────
# Fix round 1: the fixture used to plant a synthetic .autonomous-team/
# config.json, which is exactly what the real code plane never ships — that
# planted file let the tree "self-resolve" in the test even though the real
# tree never can, so the suite never exercised the fallback path that fires
# in production. No config.json is planted anywhere below. Instead the test
# passes --code-repo explicitly, the way a real caller does (resolved once,
# in the caller's own checkout, before calling build), and a guard script
# checks the exact value the guard subprocess actually sees for
# AUTONOMOUS_TEAM_REPO — proving both that the guard ran and that it saw the
# right value, not a fallback.
echo ""
echo "=== D#2622 Case: build runs the full run-guards.sh suite and passes on a guard-clean tree (item 1) ==="
FX_RUNGUARDS_OK="$(_fixture_repo)"
mkdir -p "$FX_RUNGUARDS_OK/scripts/ci" "$FX_RUNGUARDS_OK/scripts/lib"
cp "$REPO_ROOT/scripts/ci/run-guards.sh" "$FX_RUNGUARDS_OK/scripts/ci/run-guards.sh"
cat > "$FX_RUNGUARDS_OK/scripts/ci/fixture-repo-check-guard.sh" <<'GUARDEOF'
#!/usr/bin/env bash
# Fails unless AUTONOMOUS_TEAM_REPO is exactly the slug this fixture's test
# case expects, so a passing run also proves the guard subprocess saw the
# caller-supplied --code-repo value and nothing else (not unset, not a
# value leaked from the caller's own shell).
if [[ "${AUTONOMOUS_TEAM_REPO:-}" != "fixture-org/fixture-repo" ]]; then
  echo "expected AUTONOMOUS_TEAM_REPO=fixture-org/fixture-repo, got '${AUTONOMOUS_TEAM_REPO:-<unset>}'" >&2
  exit 1
fi
exit 0
GUARDEOF
COMMIT_RUNGUARDS_OK_BASE="$(_d2578_stage_and_commit "$FX_RUNGUARDS_OK" "base for a guard-clean tree" \
  scripts/ci/run-guards.sh scripts/ci/fixture-repo-check-guard.sh)"

LOCAL_RUNGUARDS_OK="$TEST_SCRATCH/d2622-ok-trivial.txt"
printf 'trivial content\n' > "$LOCAL_RUNGUARDS_OK"
# env -u: the fixture carries no config.json (the real tree never does
# either), and this shell has no AUTONOMOUS_TEAM_REPO of its own — the only
# way the guard subprocess can see the right value is via --code-repo.
OUT_RUNGUARDS_OK="$(cd "$FX_RUNGUARDS_OK" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
  --target-ref "$COMMIT_RUNGUARDS_OK_BASE" --base-ref "$COMMIT_RUNGUARDS_OK_BASE" \
  --code-repo "fixture-org/fixture-repo" \
  --branch test --message "d2622 clean guard run" "trivial.txt=$LOCAL_RUNGUARDS_OK" 2>"$TEST_SCRATCH/d2622-ok.err")"
RC_RUNGUARDS_OK=$?

if [[ "$RC_RUNGUARDS_OK" -eq 0 && "$OUT_RUNGUARDS_OK" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "item1 (D#2622): build exits 0 and prints a commit sha on a guard-clean tree, AUTONOMOUS_TEAM_REPO unset"
else
  _fail "item1 (D#2622): expected exit 0 with a commit sha, got rc=$RC_RUNGUARDS_OK stdout='$OUT_RUNGUARDS_OK': $(cat "$TEST_SCRATCH/d2622-ok.err")"
fi
if grep -q 'run-guards: OK' "$TEST_SCRATCH/d2622-ok.err"; then
  _pass "item1 (D#2622): build's stderr contains 'run-guards: OK'"
else
  _fail "item1 (D#2622): build's stderr does not contain 'run-guards: OK': $(cat "$TEST_SCRATCH/d2622-ok.err")"
fi
if grep -qE '0 failed' "$TEST_SCRATCH/d2622-ok.err"; then
  _pass "item1 (D#2622): build's stderr contains a summary line with '0 failed'"
else
  _fail "item1 (D#2622): build's stderr does not contain a '0 failed' summary: $(cat "$TEST_SCRATCH/d2622-ok.err")"
fi

# ── D#2622 Case: a leaked ambient AUTONOMOUS_TEAM_REPO must not reach the
#                guards (item 4 / fix round 1) ──────────────────────────────
# Reproduces the reviewer's second finding directly: export an arbitrary,
# wrong value into the CALLING shell before invoking build, still pass the
# correct --code-repo, and confirm the guard subprocess sees only the
# --code-repo value — never the caller's own exported one.
echo ""
echo "=== D#2622 Case: a bogus caller-exported AUTONOMOUS_TEAM_REPO does not reach the guard subprocess ==="
OUT_RUNGUARDS_LEAK="$(cd "$FX_RUNGUARDS_OK" && AUTONOMOUS_TEAM_REPO="LEAKED-org/LEAKED-repo" code_plane_pr build \
  --target-ref "$COMMIT_RUNGUARDS_OK_BASE" --base-ref "$COMMIT_RUNGUARDS_OK_BASE" \
  --code-repo "fixture-org/fixture-repo" \
  --branch test --message "d2622 leaked env must not reach guards" "trivial.txt=$LOCAL_RUNGUARDS_OK" 2>"$TEST_SCRATCH/d2622-leak.err")"
RC_RUNGUARDS_LEAK=$?

if [[ "$RC_RUNGUARDS_LEAK" -eq 0 && "$OUT_RUNGUARDS_LEAK" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "leaked-env (D#2622): build still exits 0 using --code-repo despite a bogus AUTONOMOUS_TEAM_REPO in the caller's shell"
else
  _fail "leaked-env (D#2622): expected exit 0 with a commit sha, got rc=$RC_RUNGUARDS_LEAK stdout='$OUT_RUNGUARDS_LEAK': $(cat "$TEST_SCRATCH/d2622-leak.err")"
fi
if grep -q 'run-guards: OK' "$TEST_SCRATCH/d2622-leak.err" && ! grep -q 'LEAKED-org/LEAKED-repo' "$TEST_SCRATCH/d2622-leak.err"; then
  _pass "leaked-env (D#2622): guard subprocess saw the --code-repo value, not the leaked one"
else
  _fail "leaked-env (D#2622): the leaked value reached the guard, or the guard did not run cleanly: $(cat "$TEST_SCRATCH/d2622-leak.err")"
fi
rm -rf "$FX_RUNGUARDS_OK"

# ── D#2622 Case: omitting --code-repo refuses loudly, never a silent pass
#                (item 2 / item 4, fix round 1) ─────────────────────────────
# Reproduces the reviewer's primary finding: with the runner present in the
# tree and no --code-repo supplied, build must refuse (exit 2) before ever
# dispatching a single guard — not fall through to whatever the caller's
# shell happens to have exported, and not silently skip the check.
echo ""
echo "=== D#2622 Case: build refuses (exit 2) when --code-repo is omitted and the runner is present ==="
FX_RUNGUARDS_NOREPO="$(_fixture_repo)"
mkdir -p "$FX_RUNGUARDS_NOREPO/scripts/ci"
cp "$REPO_ROOT/scripts/ci/run-guards.sh" "$FX_RUNGUARDS_NOREPO/scripts/ci/run-guards.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FX_RUNGUARDS_NOREPO/scripts/ci/fixture-clean-guard.sh"
COMMIT_RUNGUARDS_NOREPO_BASE="$(_d2578_stage_and_commit "$FX_RUNGUARDS_NOREPO" "base, no --code-repo case" \
  scripts/ci/run-guards.sh scripts/ci/fixture-clean-guard.sh)"

LOCAL_RUNGUARDS_NOREPO="$TEST_SCRATCH/d2622-norepo-trivial.txt"
printf 'trivial content\n' > "$LOCAL_RUNGUARDS_NOREPO"
# Tried once with a bogus value ALSO exported ambiently, so a regression
# that silently falls back to the environment is caught even though it
# would "work" by accident in the plain-unset case.
OUT_RUNGUARDS_NOREPO="$(cd "$FX_RUNGUARDS_NOREPO" && AUTONOMOUS_TEAM_REPO="LEAKED-org/LEAKED-repo" code_plane_pr build \
  --target-ref "$COMMIT_RUNGUARDS_NOREPO_BASE" --base-ref "$COMMIT_RUNGUARDS_NOREPO_BASE" \
  --branch test --message "d2622 no code-repo given" "trivial.txt=$LOCAL_RUNGUARDS_NOREPO" 2>"$TEST_SCRATCH/d2622-norepo.err")"
RC_RUNGUARDS_NOREPO=$?

if [[ "$RC_RUNGUARDS_NOREPO" -eq 2 ]]; then
  _pass "no-code-repo (D#2622): build refuses with exit 2 when --code-repo is omitted"
else
  _fail "no-code-repo (D#2622): expected exit 2, got $RC_RUNGUARDS_NOREPO (stdout='$OUT_RUNGUARDS_NOREPO'): $(cat "$TEST_SCRATCH/d2622-norepo.err")"
fi
if grep -q -- '--code-repo' "$TEST_SCRATCH/d2622-norepo.err"; then
  _pass "no-code-repo (D#2622): stderr names --code-repo as the missing input"
else
  _fail "no-code-repo (D#2622): stderr does not mention --code-repo: $(cat "$TEST_SCRATCH/d2622-norepo.err")"
fi
if grep -qE '^--- fixture-clean-guard\.sh$' "$TEST_SCRATCH/d2622-norepo.err"; then
  _fail "no-code-repo (D#2622): run-guards.sh was dispatched at all — refusal must happen before any guard runs: $(cat "$TEST_SCRATCH/d2622-norepo.err")"
else
  _pass "no-code-repo (D#2622): refusal happens before run-guards.sh dispatches any guard"
fi
rm -rf "$FX_RUNGUARDS_NOREPO"

# ── D#2622 Case: a behavioural regression is refused (item 2) ───────────────
# Plants a canonical-shaped spawn id in a NEW tracked file so
# no-planted-spawn-ids-guard.py fails — a `git ls-files`-based guard, not one
# of the three derived-file guards, so this exercises the materialized git
# index (_cpp_materialize_git_index), not just the archive-only path.
# Fix round 1: no planted config.json here either — --code-repo is passed
# explicitly and the ambient shell has no AUTONOMOUS_TEAM_REPO of its own.
echo ""
echo "=== D#2622 Case: build refuses a behavioural (non-derived-file) guard failure (item 2) ==="
FX_RUNGUARDS_FAIL="$(_fixture_repo)"
mkdir -p "$FX_RUNGUARDS_FAIL/scripts/ci" "$FX_RUNGUARDS_FAIL/docs"
cp "$REPO_ROOT/scripts/ci/run-guards.sh" "$FX_RUNGUARDS_FAIL/scripts/ci/run-guards.sh"
cp "$REPO_ROOT/scripts/ci/no-planted-spawn-ids-guard.py" "$FX_RUNGUARDS_FAIL/scripts/ci/no-planted-spawn-ids-guard.py"
printf 'benign doc content, no plant here\n' > "$FX_RUNGUARDS_FAIL/docs/notes.md"
COMMIT_RUNGUARDS_FAIL_BASE="$(_d2578_stage_and_commit "$FX_RUNGUARDS_FAIL" "base for a guard-clean tree, item 2" \
  scripts/ci/run-guards.sh scripts/ci/no-planted-spawn-ids-guard.py docs/notes.md)"

LOCAL_PLANT="$TEST_SCRATCH/d2622-planted.md"
# Assembled from two separate fragments, same discipline
# no-planted-spawn-ids-guard.py uses for its own source: this test file is
# ITSELF a tracked file the real run-guards.sh scans, so writing the tag
# immediately adjacent to a canonical-shaped id as one literal here would
# plant a hit against this very test file.
PLANT_TAG_D2622="hook_event_id="
PLANT_ID_D2622="executor-42-1735000000"
printf 'a doc with a planted spawn id: %s%s\n' "$PLANT_TAG_D2622" "$PLANT_ID_D2622" > "$LOCAL_PLANT"
OUT_RUNGUARDS_FAIL="$(cd "$FX_RUNGUARDS_FAIL" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
  --target-ref "$COMMIT_RUNGUARDS_FAIL_BASE" --base-ref "$COMMIT_RUNGUARDS_FAIL_BASE" \
  --code-repo "fixture-org/fixture-repo" \
  --branch test --message "d2622 planted id trips the guard" "docs/planted.md=$LOCAL_PLANT" 2>"$TEST_SCRATCH/d2622-fail.err")"
RC_RUNGUARDS_FAIL=$?

if [[ "$RC_RUNGUARDS_FAIL" -eq 5 ]]; then
  _pass "item2 (D#2622): build exits 5 (documented refusal code) when a behavioural guard fails"
else
  _fail "item2 (D#2622): expected exit 5, got $RC_RUNGUARDS_FAIL (stdout='$OUT_RUNGUARDS_FAIL'): $(cat "$TEST_SCRATCH/d2622-fail.err")"
fi
if [[ -z "$OUT_RUNGUARDS_FAIL" ]]; then
  _pass "item2 (D#2622): build prints no commit sha when the behavioural guard refuses"
else
  _fail "item2 (D#2622): expected empty stdout on guard refusal, got '$OUT_RUNGUARDS_FAIL'"
fi
if grep -q 'no-planted-spawn-ids-guard.py' "$TEST_SCRATCH/d2622-fail.err"; then
  _pass "item2 (D#2622): build's stderr names the failing guard by filename"
else
  _fail "item2 (D#2622): build's stderr does not name no-planted-spawn-ids-guard.py: $(cat "$TEST_SCRATCH/d2622-fail.err")"
fi
rm -rf "$FX_RUNGUARDS_FAIL"

# ── D#2638 Case: --code-repo must be shaped like owner/name ──────────────────
# The security reviewer on code-plane PR #242 tried injection-shaped values
# ($(...), backticks, ;touch, ../../etc) as the slug and found no injection —
# the value only ever becomes a quoted env assignment, never a live call. But
# a malformed slug was still accepted silently and handed to every guard as
# AUTONOMOUS_TEAM_REPO with no signal that anything was wrong. These cases
# confirm a malformed slug is refused at argument-parsing, before any guard
# runs, while a real owner/name slug and the empty (omitted) case behave
# exactly as they did before this change.
echo ""
echo "=== D#2638 Case: --code-repo shape validation ==="
FX_SHAPE="$(_fixture_repo)"
mkdir -p "$FX_SHAPE/scripts/ci"
cp "$REPO_ROOT/scripts/ci/run-guards.sh" "$FX_SHAPE/scripts/ci/run-guards.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FX_SHAPE/scripts/ci/fixture-shape-guard.sh"
COMMIT_SHAPE_BASE="$(_d2578_stage_and_commit "$FX_SHAPE" "base for --code-repo shape cases" \
  scripts/ci/run-guards.sh scripts/ci/fixture-shape-guard.sh)"

LOCAL_SHAPE="$TEST_SCRATCH/d2638-trivial.txt"
printf 'trivial content\n' > "$LOCAL_SHAPE"

# item 1: a bare word with no slash
OUT_SHAPE_FOO="$(cd "$FX_SHAPE" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
  --target-ref "$COMMIT_SHAPE_BASE" --base-ref "$COMMIT_SHAPE_BASE" \
  --code-repo "foo" \
  --branch test --message "d2638 foo" "trivial.txt=$LOCAL_SHAPE" 2>"$TEST_SCRATCH/d2638-foo.err")"
RC_SHAPE_FOO=$?
if [[ "$RC_SHAPE_FOO" -eq 2 ]]; then
  _pass "item1 (D#2638): --code-repo foo exits 2"
else
  _fail "item1 (D#2638): expected exit 2, got $RC_SHAPE_FOO (stdout='$OUT_SHAPE_FOO'): $(cat "$TEST_SCRATCH/d2638-foo.err")"
fi
if grep -q -- '--code-repo' "$TEST_SCRATCH/d2638-foo.err" && grep -q "foo" "$TEST_SCRATCH/d2638-foo.err"; then
  _pass "item1 (D#2638): stderr names both --code-repo and the bad value"
else
  _fail "item1 (D#2638): stderr missing --code-repo or the value: $(cat "$TEST_SCRATCH/d2638-foo.err")"
fi
if grep -qF -- '--- fixture-shape-guard.sh' "$TEST_SCRATCH/d2638-foo.err"; then
  _fail "item1 (D#2638): fixture-shape-guard.sh was dispatched — refusal must happen before any guard runs: $(cat "$TEST_SCRATCH/d2638-foo.err")"
else
  _pass "item1 (D#2638): refusal happens before any guard dispatches"
fi

# item 2: further malformed shapes, each refused before any guard runs
for D2638_CASE in "a/b/c" '$(x)' "../.." "owner/"; do
  D2638_TAG="$(printf '%s' "$D2638_CASE" | tr -c 'A-Za-z0-9' '_')"
  OUT_SHAPE="$(cd "$FX_SHAPE" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
    --target-ref "$COMMIT_SHAPE_BASE" --base-ref "$COMMIT_SHAPE_BASE" \
    --code-repo "$D2638_CASE" \
    --branch test --message "d2638 $D2638_TAG" "trivial.txt=$LOCAL_SHAPE" 2>"$TEST_SCRATCH/d2638-$D2638_TAG.err")"
  RC_SHAPE=$?
  if [[ "$RC_SHAPE" -eq 2 ]]; then
    _pass "item2 (D#2638): --code-repo '$D2638_CASE' exits 2"
  else
    _fail "item2 (D#2638): --code-repo '$D2638_CASE' expected exit 2, got $RC_SHAPE (stdout='$OUT_SHAPE'): $(cat "$TEST_SCRATCH/d2638-$D2638_TAG.err")"
  fi
  if grep -qF -- '--- fixture-shape-guard.sh' "$TEST_SCRATCH/d2638-$D2638_TAG.err"; then
    _fail "item2 (D#2638): --code-repo '$D2638_CASE' dispatched a guard — refusal must happen first: $(cat "$TEST_SCRATCH/d2638-$D2638_TAG.err")"
  else
    _pass "item2 (D#2638): --code-repo '$D2638_CASE' refused before any guard dispatched"
  fi
done

# item 3: a real owner/name slug behaves exactly as today — the guard runs
# and build succeeds
OUT_SHAPE_OK="$(cd "$FX_SHAPE" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
  --target-ref "$COMMIT_SHAPE_BASE" --base-ref "$COMMIT_SHAPE_BASE" \
  --code-repo "fixture-org/fixture-repo" \
  --branch test --message "d2638 valid slug" "trivial.txt=$LOCAL_SHAPE" 2>"$TEST_SCRATCH/d2638-ok.err")"
RC_SHAPE_OK=$?
if [[ "$RC_SHAPE_OK" -eq 0 && "$OUT_SHAPE_OK" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "item3 (D#2638): --code-repo fixture-org/fixture-repo still exits 0 with a commit sha"
else
  _fail "item3 (D#2638): expected exit 0 with a commit sha, got rc=$RC_SHAPE_OK stdout='$OUT_SHAPE_OK': $(cat "$TEST_SCRATCH/d2638-ok.err")"
fi
if grep -qF -- '--- fixture-shape-guard.sh' "$TEST_SCRATCH/d2638-ok.err"; then
  _pass "item3 (D#2638): a valid slug still reaches the guard"
else
  _fail "item3 (D#2638): a valid slug did not reach the guard: $(cat "$TEST_SCRATCH/d2638-ok.err")"
fi

# item 4: an explicit empty value behaves exactly as today — refused by the
# pre-existing run-guards.sh gate, not by the new shape check
OUT_SHAPE_EMPTY="$(cd "$FX_SHAPE" && unset AUTONOMOUS_TEAM_REPO && code_plane_pr build \
  --target-ref "$COMMIT_SHAPE_BASE" --base-ref "$COMMIT_SHAPE_BASE" \
  --code-repo "" \
  --branch test --message "d2638 empty value" "trivial.txt=$LOCAL_SHAPE" 2>"$TEST_SCRATCH/d2638-empty.err")"
RC_SHAPE_EMPTY=$?
if [[ "$RC_SHAPE_EMPTY" -eq 2 ]]; then
  _pass "item4 (D#2638): --code-repo '' still exits 2"
else
  _fail "item4 (D#2638): expected exit 2, got $RC_SHAPE_EMPTY (stdout='$OUT_SHAPE_EMPTY'): $(cat "$TEST_SCRATCH/d2638-empty.err")"
fi
if grep -q 'REFUSED' "$TEST_SCRATCH/d2638-empty.err" && grep -q 'no --code-repo was supplied' "$TEST_SCRATCH/d2638-empty.err"; then
  _pass "item4 (D#2638): the empty value still hits the unchanged run-guards.sh refusal message"
else
  _fail "item4 (D#2638): the empty value did not hit the expected refusal message: $(cat "$TEST_SCRATCH/d2638-empty.err")"
fi
rm -rf "$FX_SHAPE"

# ── Case: --mode flips an existing 100644 path to 100755 (D#2633 item 1) ─────
echo ""
echo "=== Case: --mode flips an existing 100644 path to 100755, content unchanged ==="
FX_MODE1="$(_fixture_repo)"
CONTENT_MODE1="same content, only the mode should change\n"
BLOB_MODE1="$(printf "$CONTENT_MODE1" | git -C "$FX_MODE1" hash-object -w --stdin)"
TREE_MODE1="$(printf '100644 blob %s\tflip.sh\n' "$BLOB_MODE1" | git -C "$FX_MODE1" mktree)"
COMMIT_MODE1="$(git -C "$FX_MODE1" commit-tree "$TREE_MODE1" -m "case mode1 target")"

LOCAL_MODE1="$TEST_SCRATCH/mode1-flip.sh"
printf "$CONTENT_MODE1" > "$LOCAL_MODE1"

OUT_MODE1="$(cd "$FX_MODE1" && code_plane_pr build --target-ref "$COMMIT_MODE1" --base-ref "$COMMIT_MODE1" \
  --branch test-branch --message "flip to executable" --mode "flip.sh=100755" \
  "flip.sh=$LOCAL_MODE1" 2>"$TEST_SCRATCH/mode1.err")"
RC_MODE1=$?

if [[ "$RC_MODE1" -eq 0 ]]; then
  _pass "item1: build exits 0 for a --mode 100644->100755 flip on unchanged content"
else
  _fail "item1: expected exit 0, got $RC_MODE1: $(cat "$TEST_SCRATCH/mode1.err")"
fi
MODE_LINE_MODE1="$(git -C "$FX_MODE1" ls-tree "$OUT_MODE1" -- flip.sh 2>/dev/null)"
if [[ "$MODE_LINE_MODE1" == 100755\ * ]]; then
  _pass "item1: the built commit's ls-tree shows 100755"
else
  _fail "item1: ls-tree does not show 100755: '$MODE_LINE_MODE1'"
fi
DIFF_SUMMARY_MODE1="$(git -C "$FX_MODE1" diff --summary "$COMMIT_MODE1" "$OUT_MODE1" 2>/dev/null)"
if [[ "$DIFF_SUMMARY_MODE1" == *"mode change 100644 => 100755"* ]]; then
  _pass "item1: git diff --summary reports 'mode change 100644 => 100755'"
else
  _fail "item1: git diff --summary did not report the expected mode change: '$DIFF_SUMMARY_MODE1'"
fi

# ── Case: --mode flips an existing 100755 path to 100644 (D#2633 item 2) ─────
echo ""
echo "=== Case: --mode flips an existing 100755 path to 100644, content unchanged ==="
FX_MODE2="$(_fixture_repo)"
CONTENT_MODE2="same content, only the mode should change back\n"
BLOB_MODE2="$(printf "$CONTENT_MODE2" | git -C "$FX_MODE2" hash-object -w --stdin)"
TREE_MODE2="$(printf '100755 blob %s\tflip.sh\n' "$BLOB_MODE2" | git -C "$FX_MODE2" mktree)"
COMMIT_MODE2="$(git -C "$FX_MODE2" commit-tree "$TREE_MODE2" -m "case mode2 target")"

LOCAL_MODE2="$TEST_SCRATCH/mode2-flip.sh"
printf "$CONTENT_MODE2" > "$LOCAL_MODE2"

OUT_MODE2="$(cd "$FX_MODE2" && code_plane_pr build --target-ref "$COMMIT_MODE2" --base-ref "$COMMIT_MODE2" \
  --branch test-branch --message "flip to non-executable" --mode "flip.sh=100644" \
  "flip.sh=$LOCAL_MODE2" 2>"$TEST_SCRATCH/mode2.err")"
RC_MODE2=$?

if [[ "$RC_MODE2" -eq 0 ]]; then
  _pass "item2: build exits 0 for a --mode 100755->100644 flip on unchanged content"
else
  _fail "item2: expected exit 0, got $RC_MODE2: $(cat "$TEST_SCRATCH/mode2.err")"
fi
MODE_LINE_MODE2="$(git -C "$FX_MODE2" ls-tree "$OUT_MODE2" -- flip.sh 2>/dev/null)"
if [[ "$MODE_LINE_MODE2" == 100644\ * ]]; then
  _pass "item2: the built commit's ls-tree shows 100644"
else
  _fail "item2: ls-tree does not show 100644: '$MODE_LINE_MODE2'"
fi
DIFF_SUMMARY_MODE2="$(git -C "$FX_MODE2" diff --summary "$COMMIT_MODE2" "$OUT_MODE2" 2>/dev/null)"
if [[ "$DIFF_SUMMARY_MODE2" == *"mode change 100755 => 100644"* ]]; then
  _pass "item2: git diff --summary reports 'mode change 100755 => 100644'"
else
  _fail "item2: git diff --summary did not report the expected mode change: '$DIFF_SUMMARY_MODE2'"
fi

# ── Case: invalid --mode values are refused (D#2633 item 3) ─────────────────
echo ""
echo "=== Case: an invalid --mode value exits 2 with no sha on stdout ==="
for BAD_MODE_VALUE in "755" "100777" ""; do
  OUT_BADMODE="$(cd "$FX_MODE1" && code_plane_pr build --target-ref "$COMMIT_MODE1" --base-ref "$COMMIT_MODE1" \
    --branch test-branch --message "bad mode value" --mode "flip.sh=$BAD_MODE_VALUE" \
    "flip.sh=$LOCAL_MODE1" 2>"$TEST_SCRATCH/badmode.err")"
  RC_BADMODE=$?
  if [[ "$RC_BADMODE" -eq 2 ]]; then
    _pass "item3: --mode flip.sh='$BAD_MODE_VALUE' exits 2"
  else
    _fail "item3: --mode flip.sh='$BAD_MODE_VALUE' expected exit 2, got $RC_BADMODE: $(cat "$TEST_SCRATCH/badmode.err")"
  fi
  if [[ -z "$OUT_BADMODE" ]]; then
    _pass "item3: --mode flip.sh='$BAD_MODE_VALUE' prints no sha on stdout"
  else
    _fail "item3: --mode flip.sh='$BAD_MODE_VALUE' printed a sha on stdout: '$OUT_BADMODE'"
  fi
done

# ── Case: --mode for an unwritten path, and conflicting duplicates (item 4) ──
echo ""
echo "=== Case: --mode on a path not being written, and conflicting duplicates, both exit 2 ==="
OUT_MODE_OTHER="$(cd "$FX_MODE1" && code_plane_pr build --target-ref "$COMMIT_MODE1" --base-ref "$COMMIT_MODE1" \
  --branch test-branch --message "mode for unwritten path" --mode "never-written.sh=100755" \
  "flip.sh=$LOCAL_MODE1" 2>"$TEST_SCRATCH/mode-other.err")"
RC_MODE_OTHER=$?
if [[ "$RC_MODE_OTHER" -eq 2 ]]; then
  _pass "item4: --mode for a path that is not a PATH=LOCALFILE pair exits 2"
else
  _fail "item4: expected exit 2, got $RC_MODE_OTHER: $(cat "$TEST_SCRATCH/mode-other.err")"
fi
if [[ -z "$OUT_MODE_OTHER" ]]; then
  _pass "item4: no sha printed when --mode targets an unwritten path"
else
  _fail "item4: printed a sha for an unwritten-path --mode: '$OUT_MODE_OTHER'"
fi

OUT_MODE_DUP="$(cd "$FX_MODE1" && code_plane_pr build --target-ref "$COMMIT_MODE1" --base-ref "$COMMIT_MODE1" \
  --branch test-branch --message "conflicting duplicate mode" \
  --mode "flip.sh=100755" --mode "flip.sh=100644" \
  "flip.sh=$LOCAL_MODE1" 2>"$TEST_SCRATCH/mode-dup.err")"
RC_MODE_DUP=$?
if [[ "$RC_MODE_DUP" -eq 2 ]]; then
  _pass "item4: --mode given twice for the same path with conflicting values exits 2"
else
  _fail "item4: expected exit 2, got $RC_MODE_DUP: $(cat "$TEST_SCRATCH/mode-dup.err")"
fi
if [[ -z "$OUT_MODE_DUP" ]]; then
  _pass "item4: no sha printed for a conflicting duplicate --mode"
else
  _fail "item4: printed a sha for a conflicting duplicate --mode: '$OUT_MODE_DUP'"
fi

# ── Case: without --mode, a locally chmod +x'd existing 100644 path still
#          builds as 100644 — today's behaviour, pinned (D#2633 item 5) ──────
echo ""
echo "=== Case: no --mode, local chmod +x is still ignored for an existing 100644 path ==="
FX_MODE5="$(_fixture_repo)"
BLOB_MODE5="$(printf 'original content\n' | git -C "$FX_MODE5" hash-object -w --stdin)"
TREE_MODE5="$(printf '100644 blob %s\tplain.sh\n' "$BLOB_MODE5" | git -C "$FX_MODE5" mktree)"
COMMIT_MODE5="$(git -C "$FX_MODE5" commit-tree "$TREE_MODE5" -m "case mode5 target")"

# The content is edited (so the build produces a real diff, distinct from
# the "no diff at all" scope-check case above) but the local file is also
# chmod +x'd — that local executable bit must still be ignored for an
# existing path when no --mode override is given.
LOCAL_MODE5="$TEST_SCRATCH/mode5-plain.sh"
printf 'edited content, local bit must not leak\n' > "$LOCAL_MODE5"
chmod +x "$LOCAL_MODE5"

OUT_MODE5="$(cd "$FX_MODE5" && code_plane_pr build --target-ref "$COMMIT_MODE5" --base-ref "$COMMIT_MODE5" \
  --branch test-branch --message "no override, local bit ignored" \
  "plain.sh=$LOCAL_MODE5" 2>"$TEST_SCRATCH/mode5.err")"
RC_MODE5=$?

if [[ "$RC_MODE5" -eq 0 ]]; then
  _pass "item5: build exits 0 with no --mode override"
else
  _fail "item5: expected exit 0, got $RC_MODE5: $(cat "$TEST_SCRATCH/mode5.err")"
fi
MODE_LINE_MODE5="$(git -C "$FX_MODE5" ls-tree "$OUT_MODE5" -- plain.sh 2>/dev/null)"
if [[ "$MODE_LINE_MODE5" == 100644\ * ]]; then
  _pass "item5: the local chmod +x bit is ignored — the built commit still shows 100644"
else
  _fail "item5: local chmod +x leaked into the built commit's mode: '$MODE_LINE_MODE5'"
fi
rm -rf "$FX_MODE1" "$FX_MODE2" "$FX_MODE5"

# ── Case: usage text documents --mode (D#2633 item 7) ────────────────────────
echo ""
echo "=== Case: usage text lists --mode <repo-path>=<100644|100755> ==="
USAGE_TEXT_MODE="$(code_plane_pr_usage 2>&1)"
if [[ "$USAGE_TEXT_MODE" == *"--mode <repo-path>=<100644|100755>"* ]]; then
  _pass "item7: code_plane_pr_usage documents --mode <repo-path>=<100644|100755>"
else
  _fail "item7: usage text is missing the --mode flag: $USAGE_TEXT_MODE"
fi
if grep -qF -- '--mode <repo-path>=<100644|100755>' "$HELPER"; then
  _pass "item7: the header's invoke-directly synopsis also lists --mode"
else
  _fail "item7: the header synopsis does not list --mode"
fi

# ── Two-repo mode (E3): fx/ branches, overlay refusal, default ref ───────────
echo ""
echo "=== Case: with code_branch_prefix set, only fx/<name> branches are built or pushed (exit 5) ==="
printf '{"code_branch_prefix": "fx/"}\n' > "$TEST_SCRATCH/cfg-prefix.json"
printf '{}\n' > "$TEST_SCRATCH/cfg-noprefix.json"
LOCAL_FX="$TEST_SCRATCH/fx-local.txt"
printf 'fx case\n' > "$LOCAL_FX"
export AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-prefix.json"
for BAD_BRANCH in main my-fix refs/heads/fx/a fx/ fx/a..b fx/a.lock "fx/a b" FX/a fx//a fx/.hid console-tab-timeline; do
  (cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
    --branch "$BAD_BRANCH" --message "m" "fx-new.txt=$LOCAL_FX" >/dev/null 2>"$TEST_SCRATCH/fxb.err")
  RC_B=$?
  if [[ "$RC_B" -eq 5 ]] && grep -q "fx/<name>" "$TEST_SCRATCH/fxb.err"; then
    _pass "prefix set: build refuses branch '$BAD_BRANCH' with exit 5"
  else
    _fail "prefix set: build with branch '$BAD_BRANCH': rc=$RC_B $(cat "$TEST_SCRATCH/fxb.err")"
  fi
done
(cd "$FX4" && code_plane_pr push --remote /nonexistent/path/does-not-exist --branch main --commit "$COMMIT_TARGET_4" --skip-guards "test" \
  >/dev/null 2>"$TEST_SCRATCH/fxp.err")
RC_P=$?
if [[ "$RC_P" -eq 5 ]]; then
  _pass "prefix set: push refuses a non-fx branch with exit 5 before any network call"
else
  _fail "prefix set: push with branch main: rc=$RC_P $(cat "$TEST_SCRATCH/fxp.err")"
fi
OUT_FX="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch fx/ok/nested-1.x --message "m" "fx-new.txt=$LOCAL_FX" 2>/dev/null)"
if [[ "$OUT_FX" =~ ^[0-9a-f]{40}$ ]]; then
  _pass "prefix set: build accepts fx/ok/nested-1.x"
else
  _fail "prefix set: build refused a valid fx branch"
fi
printf '{"code_branch_prefix": "../"}\n' > "$TEST_SCRATCH/cfg-badprefix.json"
(cd "$FX4" && AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-badprefix.json" code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch ../x --message "m" "fx-new.txt=$LOCAL_FX" >/dev/null 2>&1)
if [[ $? -eq 5 ]]; then
  _pass "a malformed code_branch_prefix in config is refused (exit 5)"
else
  _fail "a malformed code_branch_prefix was accepted"
fi

echo ""
echo "=== Case: with code_branch_prefix unset, branch names are unchecked (unchanged) ==="
for ANY_BRANCH in main my-fix console-tab-timeline forge-apps-fa01 engine/a; do
  OUT_NP="$(cd "$FX4" && AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-noprefix.json" code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
    --branch "$ANY_BRANCH" --message "m" "fx-new.txt=$LOCAL_FX" 2>/dev/null)"
  if [[ "$OUT_NP" =~ ^[0-9a-f]{40}$ ]]; then
    _pass "prefix unset: build accepts branch '$ANY_BRANCH'"
  else
    _fail "prefix unset: build refused branch '$ANY_BRANCH'"
  fi
done
echo ""
echo "=== Case: fx/ is reserved for the cloud's install unless code_branch_prefix is fx/ (exit 5) ==="
for RES_BRANCH in fx/a fx/issue-19; do
  for RES_CFG in "$TEST_SCRATCH/cfg-noprefix.json" "$TEST_SCRATCH/cfg-other-prefix.json"; do
    [[ -f "$TEST_SCRATCH/cfg-other-prefix.json" ]] || printf '{"code_branch_prefix": "engine/"}\n' > "$TEST_SCRATCH/cfg-other-prefix.json"
    (cd "$FX4" && AUTONOMOUS_TEAM_CONFIG="$RES_CFG" code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
      --branch "$RES_BRANCH" --message "m" "fx-new.txt=$LOCAL_FX" >/dev/null 2>"$TEST_SCRATCH/res.err"); RC_RES=$?
    if [[ "$RC_RES" -eq 5 ]] && grep -q "reserved for the cloud's install" "$TEST_SCRATCH/res.err" && grep -q "engine/<name>" "$TEST_SCRATCH/res.err"; then
      _pass "build refuses '$RES_BRANCH' ($(basename "$RES_CFG")) with the reserved-prefix message"
    else
      _fail "build did not refuse '$RES_BRANCH' ($(basename "$RES_CFG")) (rc=$RC_RES): $(cat "$TEST_SCRATCH/res.err")"
    fi
  done
  (cd "$FX4" && AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-noprefix.json" code_plane_pr push --remote /nonexistent/path/does-not-exist --branch "$RES_BRANCH" --commit "$COMMIT_TARGET_4" --skip-guards "test" \
    >/dev/null 2>"$TEST_SCRATCH/res.err"); RC_RES=$?
  if [[ "$RC_RES" -eq 5 ]] && grep -q "reserved for the cloud's install" "$TEST_SCRATCH/res.err"; then
    _pass "push refuses '$RES_BRANCH' with the reserved-prefix message"
  else
    _fail "push did not refuse '$RES_BRANCH' (rc=$RC_RES): $(cat "$TEST_SCRATCH/res.err")"
  fi
done
(cd "$FX4" && AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-noprefix.json" code_plane_pr push --remote /nonexistent/path/does-not-exist --branch my-fix --commit "$COMMIT_TARGET_4" --skip-guards "test" \
  >/dev/null 2>"$TEST_SCRATCH/npp.err")
if ! grep -q "REFUSED" "$TEST_SCRATCH/npp.err"; then
  _pass "prefix unset: push does not refuse a plain branch name (fails later, at the missing remote)"
else
  _fail "prefix unset: push refused a plain branch: $(cat "$TEST_SCRATCH/npp.err")"
fi
unset AUTONOMOUS_TEAM_CONFIG

echo ""
echo "=== Case: paths on the overlay list are refused (exit 5) ==="
OVERLAY="$TEST_SCRATCH/plane-overlay.txt"
cat > "$OVERLAY" <<'OVL'
# private to this install
.autonomous-team/
docs/private/**
secrets.env
notes/*.md
OVL
printf 'x\n' > "$TEST_SCRATCH/ovl-local.txt"
GLOB_OVERLAY="$TEST_SCRATCH/glob-overlay.txt"
printf '**/*.pem\n**/secret/**\nsrc/**/gen\ncaf\xc3\xa9/**\n' > "$GLOB_OVERLAY"
for GL_PATH in "a.pem" "x/y/a.pem" "secret/k" "a/secret/k" "a/b/secret/c/d" "src/gen" "src/a/gen" "src/a/b/gen/f" "cafe\xcc\x81/x.txt"; do
  GL_PATH="$(printf "$GL_PATH")"
  (cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$GLOB_OVERLAY" \
    --branch engine/ovl --message "m" "$GL_PATH=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/gl.err")
  RC_G=$?
  if [[ "$RC_G" -eq 5 ]]; then
    _pass "glob overlay refuses '$GL_PATH' (root-level and nested)"
  else
    _fail "glob overlay let '$GL_PATH' through: rc=$RC_G"
  fi
done
for GL_OK in "a.pem.txt" "secrets/k" "src/generated" "other/gen"; do
  OUT_GL="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$GLOB_OVERLAY" \
    --branch engine/ovl --message "m" "$GL_OK=$TEST_SCRATCH/ovl-local.txt" 2>/dev/null)"
  if [[ "$OUT_GL" =~ ^[0-9a-f]{40}$ ]]; then
    _pass "glob overlay allows '$GL_OK'"
  else
    _fail "glob overlay wrongly refused '$GL_OK'"
  fi
done
for OV_PATH in ".autonomous-team/config.json" "docs/private/a/b.md" "secrets.env" "notes/todo.md" "SECRETS.ENV" "./secrets.env" "docs/../secrets.env"; do
  (cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$OVERLAY" \
    --branch engine/ovl --message "m" "$OV_PATH=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/ovl.err")
  RC_O=$?
  if [[ "$RC_O" -eq 5 ]] && grep -q "overlay list" "$TEST_SCRATCH/ovl.err"; then
    _pass "overlay refuses '$OV_PATH' with exit 5"
  else
    _fail "overlay '$OV_PATH': rc=$RC_O $(cat "$TEST_SCRATCH/ovl.err")"
  fi
done
for OK_PATH in "src/app.txt" "notes/sub/todo.md" "docs/public.md" "secrets.env.example"; do
  OUT_OV="$(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$OVERLAY" \
    --branch engine/ovl --message "m" "$OK_PATH=$TEST_SCRATCH/ovl-local.txt" 2>/dev/null)"
  if [[ "$OUT_OV" =~ ^[0-9a-f]{40}$ ]]; then
    _pass "overlay allows '$OK_PATH'"
  else
    _fail "overlay wrongly refused '$OK_PATH'"
  fi
done
(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch engine/ovl --message "m" "src/app.txt=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>&1)
if [[ $? -eq 0 ]]; then
  _pass "an absent default overlay file refuses nothing"
else
  _fail "an absent default overlay file blocked a build"
fi
(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$TEST_SCRATCH/no-such-overlay.txt" \
  --branch engine/ovl --message "m" "src/app.txt=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>&1)
if [[ $? -eq 5 ]]; then
  _pass "a named overlay file that is missing refuses"
else
  _fail "a missing named overlay file let a build through"
fi
# The default location is the caller's checkout: <toplevel>/.autonomous-team/plane-overlay.txt
mkdir -p "$FX4/.autonomous-team"
printf 'blocked/**\n' > "$FX4/.autonomous-team/plane-overlay.txt"
(cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" \
  --branch engine/ovl --message "m" "blocked/x.txt=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/ovl-def.err")
if [[ $? -eq 5 ]]; then
  _pass "the checkout's own .autonomous-team/plane-overlay.txt is read by default"
else
  _fail "default overlay location not honoured: $(cat "$TEST_SCRATCH/ovl-def.err")"
fi
printf 'elsewhere/**\n' > "$TEST_SCRATCH/further-overlay.txt"
for BLOCKED in blocked/x.txt elsewhere/x.txt; do
  (cd "$FX4" && code_plane_pr build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$TEST_SCRATCH/further-overlay.txt" \
    --branch engine/ovl --message "m" "$BLOCKED=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>&1)
  if [[ $? -eq 5 ]]; then
    _pass "a named overlay list adds to the default one: $BLOCKED refused"
  else
    _fail "with a named list, $BLOCKED was built"
  fi
done
rm -rf "$FX4/.autonomous-team"

echo ""
echo "=== Case: repeated ** in one overlay entry does not backtrack (FU-563) ==="
# 14 consecutive **/ against a 60-segment path that does not match used to run
# for minutes. Consecutive **/ collapse to one, so this must finish at once.
DEEP14="$(printf '**/%.0s' {1..14})zz"
DEEP_PATH="$(printf 'a/%.0s' {1..59})b"
DEEP_OVERLAY="$TEST_SCRATCH/deep-overlay.txt"
printf '%s\n' "$DEEP14" > "$DEEP_OVERLAY"
T0=$(date +%s%N)
(cd "$FX4" && timeout 20 bash "$HELPER" build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$DEEP_OVERLAY" \
  --branch engine/ovl --message "m" "$DEEP_PATH=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/deep.err")
RC_D=$?
MS=$(( ($(date +%s%N) - T0) / 1000000 ))
if [[ "$RC_D" -eq 0 && "$MS" -lt 3000 ]]; then
  _pass "14x **/ against a 60-segment path allowed in ${MS}ms"
else
  _fail "14x **/ overlay: rc=$RC_D after ${MS}ms: $(cat "$TEST_SCRATCH/deep.err")"
fi
printf '%s\n' "${DEEP14%zz}secret.pem" > "$DEEP_OVERLAY"
(cd "$FX4" && timeout 20 bash "$HELPER" build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$DEEP_OVERLAY" \
  --branch engine/ovl --message "m" "x/y/secret.pem=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/deep.err")
if [[ $? -eq 5 ]]; then
  _pass "collapsed **/**/ still matches like a single **/"
else
  _fail "collapsed **/ entry no longer matches: $(cat "$TEST_SCRATCH/deep.err")"
fi
printf 'a/**/b/**/c/**/d/**/e/**/f\n' > "$DEEP_OVERLAY"
(cd "$FX4" && timeout 20 bash "$HELPER" build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$DEEP_OVERLAY" \
  --branch engine/ovl --message "m" "src/app.txt=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/deep.err")
if [[ $? -eq 5 ]] && grep -q "too many '\*\*' wildcards" "$TEST_SCRATCH/deep.err"; then
  _pass "an entry over the ** cap is refused with a clear error"
else
  _fail "over-cap overlay entry not refused clearly: $(cat "$TEST_SCRATCH/deep.err")"
fi

echo ""
echo "=== Case: chained single * in one segment is refused fast (FU-566) ==="
STAR_ENTRY="$(printf '*a%.0s' {1..40})b"
STAR_PATH="$(printf 'a%.0s' {1..60})"
printf '%s\n' "$STAR_ENTRY" > "$DEEP_OVERLAY"
T0=$(date +%s%N)
(cd "$FX4" && timeout 20 bash "$HELPER" build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$DEEP_OVERLAY" \
  --branch engine/ovl --message "m" "$STAR_PATH=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/deep.err")
RC_S=$?
MS=$(( ($(date +%s%N) - T0) / 1000000 ))
if [[ "$RC_S" -eq 5 && "$MS" -lt 1000 ]] && grep -q "too many '\*' wildcards in one path segment" "$TEST_SCRATCH/deep.err"; then
  _pass "40 chained * in one segment refused in ${MS}ms"
else
  _fail "star chain: rc=$RC_S after ${MS}ms: $(cat "$TEST_SCRATCH/deep.err")"
fi
printf '*a*b*c*d\n' > "$DEEP_OVERLAY"
(cd "$FX4" && timeout 20 bash "$HELPER" build --base-ref "$COMMIT_BASE_4" --target-ref "$COMMIT_TARGET_4" --overlay-file "$DEEP_OVERLAY" \
  --branch engine/ovl --message "m" "1a2b3c4d=$TEST_SCRATCH/ovl-local.txt" >/dev/null 2>"$TEST_SCRATCH/deep.err")
if [[ $? -eq 5 ]] && ! grep -q "too many" "$TEST_SCRATCH/deep.err"; then
  _pass "an entry at the * cap still matches"
else
  _fail "entry at the * cap no longer matches: $(cat "$TEST_SCRATCH/deep.err")"
fi

echo ""
echo "=== Case: default-ref follows code_default_branch ==="
printf '{"code_default_branch": "trunk"}\n' > "$TEST_SCRATCH/cfg-trunk.json"
printf '{}\n' > "$TEST_SCRATCH/cfg-empty.json"
if [[ "$(AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-trunk.json" bash "$HELPER" default-ref)" == "code-plane/trunk" ]]; then
  _pass "default-ref prints code-plane/trunk when code_default_branch is trunk"
else
  _fail "default-ref did not follow code_default_branch"
fi
if [[ "$(AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-empty.json" bash "$HELPER" default-ref)" == "code-plane/main" ]]; then
  _pass "default-ref falls back to code-plane/main when unset"
else
  _fail "default-ref fallback is not code-plane/main"
fi
if grep -q 'code-plane/main' <(sed -n '/^code_plane_pr_build()/,$p' "$HELPER" | grep -v '^[[:space:]]*#' | grep -v 'falls back\|when unset\|code-plane/main when'); then
  _fail "a hard-coded code-plane/main remains in the helper's code"
else
  _pass "no hard-coded code-plane/main in the helper's code paths"
fi

echo ""
echo "=== Case: two-repo mode never deletes a merged branch ==="
TRM="$REPO_ROOT/scripts/lib/two-repo-mode.sh"
printf '{"repo": "o/private", "code_repo": "o/public", "code_default_branch": "main"}\n' > "$TEST_SCRATCH/cfg-two.json"
printf '{"repo": "o/private"}\n' > "$TEST_SCRATCH/cfg-one.json"
printf '{"repo": "o/same", "code_repo": "o/same", "code_default_branch": "main"}\n' > "$TEST_SCRATCH/cfg-same.json"
if AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-two.json" bash -c 'source "$1"; two_repo_mode_active' _ "$TRM" \
   && ! AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-one.json" bash -c 'source "$1"; two_repo_mode_active' _ "$TRM" \
   && ! AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-same.json" bash -c 'source "$1"; two_repo_mode_active' _ "$TRM"; then
  _pass "two_repo_mode_active: true for two repos, false for one repo or the same repo"
else
  _fail "two_repo_mode_active gave a wrong answer"
fi
CI_LIB="$REPO_ROOT/scripts/lib/ci-status-check.sh"
ARGS_TWO="$(AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-two.json" CI_MERGE_MODE=echo bash -c 'source "$1"; ci_merge_sha_pinned 5 o/public abc123 delete' _ "$CI_LIB" 2>/dev/null)"
ARGS_ONE="$(AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-one.json" CI_MERGE_MODE=echo bash -c 'source "$1"; ci_merge_sha_pinned 5 o/public abc123 delete' _ "$CI_LIB" 2>/dev/null)"
if [[ "$ARGS_TWO" == *CI_MERGE_ARGS* && "$ARGS_TWO" != *--delete-branch* && "$ARGS_ONE" == *--delete-branch* ]]; then
  _pass "ci_merge_sha_pinned drops --delete-branch in two-repo mode and keeps it otherwise"
else
  _fail "ci_merge_sha_pinned branch deletion: two='$ARGS_TWO' one='$ARGS_ONE'"
fi

# ── Summary ───────────────────────────────────────────────────────────────────
rm -rf "$FX4" "$FX6" "$FX8"

# ── Case: push sends only one commit on top of the public history ─────────────
# Local bare repo as the code repository; --skip-guards on every call, so these
# also show that the flag does not skip the check.
echo ""
echo "=== Case: push refuses anything but one commit on the code repository's default branch ==="
PUB="$TEST_SCRATCH/push-case/example-owner/product.git"
mkdir -p "$PUB"
git init -q --bare -b main "$PUB"
W="$(_fixture_repo)"
printf '{"code_repo": "example-owner/product"}\n' > "$TEST_SCRATCH/cfg-push.json"
export AUTONOMOUS_TEAM_CONFIG="$TEST_SCRATCH/cfg-push.json"
git -C "$W" remote add code-plane "$PUB"
_commit() { # <message> [parent ...]
  local msg="$1" tree p; shift
  local -a args=()
  tree="$(printf '100644 blob %s\tf\n' "$(printf '%s\n' "$msg" | git -C "$W" hash-object -w --stdin)" | git -C "$W" mktree)"
  for p in "$@"; do args+=(-p "$p"); done
  git -C "$W" commit-tree "$tree" "${args[@]}" -m "$msg"
}
OLD="$(_commit "public one")"
TIP="$(_commit "public two" "$OLD")"
git -C "$W" push -q code-plane "$TIP:refs/heads/main"
PRIVATE="$(_commit "private two" "$(_commit "private one")")"
git -C "$W" update-ref HEAD "$PRIVATE"

_push() { # <commit> <branch>; sets RC
  (cd "$W" && code_plane_pr push --remote code-plane --branch "$2" --commit "$1" --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
}
_refused() { # <name> <commit> <exit> <text>
  _push "$2" refused-branch
  if [[ "$RC" -eq "$3" ]] && grep -q "$4" "$TEST_SCRATCH/pp.out" \
     && ! git -C "$PUB" rev-parse -q --verify refs/heads/refused-branch >/dev/null; then
    _pass "push refuses $1"
  else
    _fail "push of $1: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
  fi
}
_refused "HEAD of the private branch" HEAD 1 "private history"
_refused "a commit with no parent" "$(_commit "root")" 1 "exactly one parent"
_refused "a merge commit" "$(_commit "merge" "$TIP" "$OLD")" 1 "exactly one parent"
_refused "a commit two ahead" "$(_commit "second" "$(_commit "first" "$TIP")")" 1 "private history"
_refused "a commit already on the branch" "$TIP" 1 "one commit ahead"

for CASE in "on-the-tip:$TIP" "on-a-stale-parent:$OLD"; do
  GOOD="$(_commit "${CASE%%:*}" "${CASE#*:}")"
  _push "$GOOD" "${CASE%%:*}"
  if [[ "$RC" -eq 0 && "$(git -C "$PUB" rev-parse "refs/heads/${CASE%%:*}" 2>/dev/null)" == "$GOOD" ]]; then
    _pass "push sends one commit ${CASE%%:*}"
  else
    _fail "push ${CASE%%:*}: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
  fi
done

GOOD="$(_commit "one more" "$TIP")"

# The default branch by name, with and without --force and with no prefix.
for FLAG in "" --force; do
  (cd "$W" && code_plane_pr push --remote code-plane --branch main --commit "$GOOD" $FLAG --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
  if [[ "$RC" -eq 5 ]] && grep -q "default branch" "$TEST_SCRATCH/pp.out" \
     && [[ "$(git -C "$PUB" rev-parse refs/heads/main)" == "$TIP" ]]; then
    _pass "push refuses the default branch ${FLAG:-without --force}"
  else
    _fail "push to main $FLAG: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
  fi
done
printf '{"code_repo": "example-owner/product", "code_default_branch": "trunk"}\n' > "$TEST_SCRATCH/cfg-push.json"
(cd "$W" && code_plane_pr push --remote code-plane --branch trunk --commit "$GOOD" --skip-guards test) \
  >"$TEST_SCRATCH/pp.out" 2>&1
RC=$?
if [[ "$RC" -eq 5 ]] && grep -q "default branch" "$TEST_SCRATCH/pp.out"; then
  _pass "push refuses a configured default branch"
else
  _fail "push to the configured default: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
printf '{"code_repo": "example-owner/product"}\n' > "$TEST_SCRATCH/cfg-push.json"

for NAME in --mirror -d +z .x a:b 'a b' a..b; do
  (cd "$W" && code_plane_pr push --remote code-plane --branch "$NAME" --commit "$GOOD" --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
  if [[ "$RC" -eq 5 ]] && grep -q "plain branch name" "$TEST_SCRATCH/pp.out"; then
    _pass "push refuses the branch name '$NAME'"
  else
    _fail "push with branch '$NAME': rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
  fi
done

# The overlay list holds for a commit that build never saw.
_tree_commit() { # <parent> <path>...
  local parent="$1" p idx="$TEST_SCRATCH/push-case/index"; shift
  rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$W" read-tree "$parent"
  for p in "$@"; do
    if [[ "$p" == -* ]]; then
      GIT_INDEX_FILE="$idx" git -C "$W" update-index --force-remove "${p#-}"
    else
      GIT_INDEX_FILE="$idx" git -C "$W" update-index --add --cacheinfo \
        "100644,$(printf 'same content\n' | git -C "$W" hash-object -w --stdin),$p"
    fi
  done
  git -C "$W" commit-tree "$(GIT_INDEX_FILE="$idx" git -C "$W" write-tree)" -p "$parent" -m change
}
mkdir -p "$W/.autonomous-team"
printf 'private/**\n' > "$W/.autonomous-team/plane-overlay.txt"
_refused "a commit that adds an overlay path" "$(_tree_commit "$TIP" private/plan.md)" 5 "overlay list"
WITH="$(_tree_commit "$TIP" private/plan.md)"
git -C "$W" push -q code-plane "$WITH:refs/heads/main"
_refused "a rename out of an overlay path" "$(_tree_commit "$WITH" -private/plan.md public.md)" 5 "overlay list"
git -C "$W" push -q --force code-plane "$TIP:refs/heads/main"
rm "$W/.autonomous-team/plane-overlay.txt"
mkdir "$W/.autonomous-team/plane-overlay.txt"
_refused "with an overlay list that cannot be read" "$GOOD" 5 "cannot be read"
rmdir "$W/.autonomous-team/plane-overlay.txt"

# Replace refs and grafts must not make private history look like one commit.
LEAK="$(_commit "leak" "$PRIVATE")"
git -C "$W" replace --graft "$LEAK" "$TIP"
_refused "a commit behind a replace ref" "$LEAK" 1 "private history"
git -C "$W" replace -d "$LEAK" >/dev/null
mkdir -p "$W/.git/info"
printf '%s %s\n' "$LEAK" "$TIP" > "$W/.git/info/grafts"
_refused "a commit behind a graft" "$LEAK" 1 "private history"
if grep -qi 'graft file' "$TEST_SCRATCH/pp.out"; then
  _fail "git's graft advice comes before the refusal: $(cat "$TEST_SCRATCH/pp.out")"
else
  _pass "the graft refusal carries no git advice"
fi
rm "$W/.git/info/grafts"

# push.followTags must not send a tag of the person's along.
TAGGED="$(_commit "tagged" "$TIP")"
git -C "$W" tag -a private-note -m "private note" "$TAGGED"
git -C "$W" config push.followTags true
for FLAG in "" --force; do
  (cd "$W" && code_plane_pr push --remote code-plane --branch "tags${FLAG}" --commit "$TAGGED" $FLAG --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
  if [[ "$RC" -eq 0 && -z "$(git -C "$PUB" tag)" ]]; then
    _pass "push sends no tag ${FLAG:-without --force}"
  else
    _fail "push ${FLAG}: rc=$RC tags=$(git -C "$PUB" tag) $(cat "$TEST_SCRATCH/pp.out")"
  fi
done

# A failing file listing refuses, and another overlay list can be named.
(cd "$W" && git() { [[ "$1" == diff-tree ]] && return 128; command git "$@"; } \
  && code_plane_pr push --remote code-plane --branch no-list --commit "$GOOD" --skip-guards test) \
  >"$TEST_SCRATCH/pp.out" 2>&1
RC=$?
if [[ "$RC" -eq 1 ]] && grep -q "could not list" "$TEST_SCRATCH/pp.out" \
   && ! git -C "$PUB" rev-parse -q --verify refs/heads/no-list >/dev/null; then
  _pass "push refuses when the changed files cannot be listed"
else
  _fail "push with a failing diff-tree: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
(cd "$W" && code_plane_pr push --remote code-plane --branch other-list --commit "$GOOD" \
  --overlay-file /dev/null --skip-guards test) >"$TEST_SCRATCH/pp.out" 2>&1
RC=$?
if [[ "$RC" -eq 2 ]] && grep -q "unknown flag" "$TEST_SCRATCH/pp.out"; then
  _pass "push takes no other overlay list"
else
  _fail "push --overlay-file: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi

# A pull request and a review fix, as the executor card says.
_build() { # <base-ref> <repo-path=local-file>...; prints the commit
  local base="$1"; shift
  (cd "$W" && code_plane_pr build --target-ref code-plane/main --base-ref "$base" --branch fix-round \
    --message change --skip-guards test "$@" 2>"$TEST_SCRATCH/build.err")
}
_send() { # <commit> [--force]; sets RC
  (cd "$W" && code_plane_pr push --remote code-plane --branch fix-round --commit "$@" --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
}
printf 'first\n' > "$TEST_SCRATCH/a.txt"
printf 'kept\n' > "$TEST_SCRATCH/b.txt"
FIRST="$(_build "$TIP" "a.txt=$TEST_SCRATCH/a.txt" "b.txt=$TEST_SCRATCH/b.txt")"
_send "$FIRST"
FIRST_RC=$RC
_send "$(_commit "on the pull request head" "$FIRST")"
if [[ "$RC" -eq 1 ]] && grep -q "list every file" "$TEST_SCRATCH/pp.out"; then
  _pass "push refuses a commit on the pull request head and says what to do"
else
  _fail "push on the head: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
printf 'fixed\n' > "$TEST_SCRATCH/a.txt"
git -C "$W" fetch -q code-plane fix-round
SECOND="$(_build "code-plane/fix-round^" "a.txt=$TEST_SCRATCH/a.txt" "b.txt=$TEST_SCRATCH/b.txt")"
_send "$SECOND"
PLAIN_RC=$RC
if grep -q "push --force" "$TEST_SCRATCH/pp.out"; then
  _pass "a rejected plain push says how a review fix goes"
else
  _fail "rejected plain push: $(cat "$TEST_SCRATCH/pp.out")"
fi
_send "$SECOND" --force
if [[ "$FIRST_RC" -eq 0 && "$PLAIN_RC" -ne 0 && "$RC" -eq 0 \
      && "$(git -C "$PUB" rev-list --count "$TIP..refs/heads/fix-round")" == 1 \
      && "$(git -C "$PUB" show refs/heads/fix-round:a.txt 2>/dev/null)" == fixed \
      && "$(git -C "$PUB" show refs/heads/fix-round:b.txt 2>/dev/null)" == kept ]]; then
  _pass "a review fix goes out with push --force: one commit with every file"
else
  _fail "review fix: first=$FIRST_RC plain=$PLAIN_RC forced=$RC $(cat "$TEST_SCRATCH/pp.out" "$TEST_SCRATCH/build.err")"
fi
THEIRS="$(_commit "somebody else" "$TIP")"
git -C "$PUB" fetch -q "$W" "$THEIRS"
git -C "$PUB" update-ref refs/heads/fix-round "$THEIRS"
# Any fetch in the clone moves the tracking ref onto their commit.
git -C "$W" fetch -q code-plane
_send "$SECOND" --force
if [[ "$(git -C "$W" rev-parse refs/remotes/code-plane/fix-round)" == "$THEIRS" && "$RC" -eq 1 ]] \
   && grep -q "at $THEIRS by t, " "$TEST_SCRATCH/pp.out" && grep -q -- "--expect $THEIRS" "$TEST_SCRATCH/pp.out" \
   && grep -q "build and push --force again" "$TEST_SCRATCH/pp.out" \
   && [[ "$(git -C "$PUB" rev-parse refs/heads/fix-round)" == "$THEIRS" ]]; then
  _pass "push --force after a fetch leaves somebody else's push and says what to do"
else
  _fail "forced push over another push: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
_send "$SECOND" --force --expect "$TIP"
if [[ "$RC" -eq 1 && "$(git -C "$PUB" rev-parse refs/heads/fix-round)" == "$THEIRS" ]]; then
  _pass "push --force --expect with another sha overwrites nothing"
else
  _fail "wrong --expect: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
_send "$SECOND" --force --expect "$THEIRS"
if [[ "$RC" -eq 0 && "$(git -C "$PUB" rev-parse refs/heads/fix-round)" == "$SECOND" ]]; then
  _pass "push --force --expect with their sha goes out"
else
  _fail "right --expect: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
git -C "$W" update-ref -d refs/worktree/code-plane-pr/pushed/fix-round
_send "$FIRST" --force
if [[ "$RC" -eq 1 && "$(git -C "$PUB" rev-parse refs/heads/fix-round)" == "$SECOND" ]]; then
  _pass "push --force without a recorded push refuses"
else
  _fail "no record: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi

# A branch that is gone was merged or removed: a forced push does not bring it back.
git -C "$W" update-ref refs/worktree/code-plane-pr/pushed/fix-round "$SECOND"
git -C "$PUB" update-ref -d refs/heads/fix-round
_send "$FIRST" --force
if [[ "$RC" -eq 1 ]] && grep -q "no longer on the code repository" "$TEST_SCRATCH/pp.out" \
   && ! git -C "$PUB" rev-parse -q --verify refs/heads/fix-round >/dev/null; then
  _pass "push --force leaves a branch it pushed and that is gone"
else
  _fail "forced push onto a gone branch: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
git -C "$W" update-ref -d refs/worktree/code-plane-pr/pushed/fix-round
_send "$FIRST" --force --expect "$SECOND"
if [[ "$RC" -eq 1 ]] && ! git -C "$PUB" rev-parse -q --verify refs/heads/fix-round >/dev/null; then
  _pass "push --force --expect leaves a branch that is gone"
else
  _fail "forced push with --expect onto a gone branch: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
_send "$FIRST" --force
if [[ "$RC" -eq 0 && "$(git -C "$PUB" rev-parse refs/heads/fix-round)" == "$FIRST" ]]; then
  _pass "push --force with nothing known still makes a new branch"
else
  _fail "forced push of a new branch: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi

# Two worktrees of one clone, as two agents have them: each has its own record.
W2="$TEST_SCRATCH/push-case/second-worktree"
git -C "$W" worktree add -q --detach --no-checkout "$W2" "$TIP"
_from() { # <worktree> <commit> [flags]; pushes to two-wt and sets RC
  local dir="$1"; shift
  (cd "$dir" && code_plane_pr push --remote code-plane --branch two-wt --commit "$@" --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
}
_head_is() { [[ "$(git -C "$PUB" rev-parse refs/heads/two-wt)" == "$1" ]]; }
BY_A="$(_commit "from a" "$TIP")"
BY_B="$(_commit "from b" "$TIP")"
_from "$W" "$BY_A"
_from "$W2" "$BY_B" --force
if [[ "$RC" -eq 1 ]] && _head_is "$BY_A" && grep -q -- "--expect $BY_A" "$TEST_SCRATCH/pp.out"; then
  _pass "another worktree's forced push is refused"
else
  _fail "second worktree forced: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
_from "$W2" "$BY_B" --force --expect "$BY_A"
if [[ "$RC" -eq 0 ]] && _head_is "$BY_B"; then
  _pass "it goes through with --expect of the head it read"
else
  _fail "second worktree with --expect: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
_from "$W" "$(_commit "from a again" "$TIP")" --force
if [[ "$RC" -eq 1 ]] && _head_is "$BY_B"; then
  _pass "the first worktree's record does not cover the other's push"
else
  _fail "first worktree forced over the second: rc=$RC $(cat "$TEST_SCRATCH/pp.out")"
fi
git -C "$W" worktree remove --force "$W2"

# The default branch changed a file the pull request changes too.
_moved() { # <commit> [flags]; pushes to the branch 'moved' and sets RC
  (cd "$W" && code_plane_pr push --remote code-plane --branch moved --commit "$@" --skip-guards test) \
    >"$TEST_SCRATCH/pp.out" 2>&1
  RC=$?
}
printf 'from the pull request\n' > "$TEST_SCRATCH/a.txt"
PR_HEAD="$(_build "$TIP" "f=$TEST_SCRATCH/a.txt" "b.txt=$TEST_SCRATCH/b.txt")"
_moved "$PR_HEAD"
printf 'from the default branch\n' > "$TEST_SCRATCH/theirs.txt"
TIP2="$(_build "$TIP" "f=$TEST_SCRATCH/theirs.txt")"
git -C "$W" push -q code-plane "$TIP2:refs/heads/main"
_build "$PR_HEAD^" "f=$TEST_SCRATCH/a.txt" "b.txt=$TEST_SCRATCH/b.txt" >/dev/null
if [[ $? -eq 3 ]]; then
  _pass "a fix built on the pull request's parent is refused as diverged"
else
  _fail "diverged fix: $(cat "$TEST_SCRATCH/build.err")"
fi
# The card's way: extract the default branch, redo the changes there, build on that sha.
TREE="$(cd "$W" && code_plane_pr extract --ref code-plane/main 2>"$TEST_SCRATCH/extract.err")"
BASE="$(grep -oE '[0-9a-f]{40}' "$TEST_SCRATCH/extract.err" | head -1)"
printf 'from the pull request, fixed\n' >> "$TREE/f"
REDONE="$(_build "$BASE" "f=$TREE/f" "b.txt=$TEST_SCRATCH/b.txt")"
_moved "$REDONE" --force --expect "$PR_HEAD"
if [[ "$RC" -eq 0 && "$BASE" == "$TIP2" \
      && "$(git -C "$PUB" rev-parse 'refs/heads/moved^')" == "$TIP2" \
      && "$(git -C "$PUB" show refs/heads/moved:f)" == $'from the default branch\nfrom the pull request, fixed' \
      && "$(git -C "$PUB" show refs/heads/moved:b.txt)" == kept ]]; then
  _pass "redone on an extracted default branch it goes out with both changes"
else
  _fail "redone fix: rc=$RC base=$BASE $(cat "$TEST_SCRATCH/pp.out" "$TEST_SCRATCH/build.err" "$TEST_SCRATCH/extract.err")"
fi
rm -rf "$TREE"
git -C "$W" push -q --force code-plane "$TIP:refs/heads/main"

git -C "$W" remote set-url --push code-plane "$TEST_SCRATCH/push-case/example-owner/plans.git"
_refused "to an address that is not the code repository" "$GOOD" 1 "is not the code repository"
git -C "$W" config --unset-all remote.code-plane.pushurl
git -C "$W" remote set-url code-plane "$TEST_SCRATCH/gone/example-owner/product.git"
_refused "after a failed fetch" "$GOOD" 7 "could not fetch"
printf '{}\n' > "$TEST_SCRATCH/cfg-push.json"
_refused "when no code_repo is set" "$GOOD" 1 "code_repo is not set"
unset AUTONOMOUS_TEAM_CONFIG
rm -rf "$W"

echo ""
echo "=== Case: a flag with nothing after it refuses in words ==="
for flag in --delete --allow-revert; do
  OUT="$(bash "$HELPER" build "$flag" 2>&1)"; RC=$?
  if [[ "$RC" -eq 2 && "$OUT" == *"build: $flag needs a value"* && "$OUT" != *"unbound variable"* ]]; then
    _pass "build $flag without a value"
  else
    _fail "build $flag without a value: rc=$RC $OUT"
  fi
done

echo ""
echo "=== Results ==="
echo "PASS: $PASS  FAIL: $FAIL"

if [[ "$FAIL" -gt 0 ]]; then
  exit 1
fi
exit 0
