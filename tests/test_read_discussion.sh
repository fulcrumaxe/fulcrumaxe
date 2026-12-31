#!/usr/bin/env bash
# tests/test_read_discussion.sh - scripts/lib/read_discussion.py, and the rule
# that no script hands Discussion text to an interpreter through the
# environment or the command line (D#101 HOOK-PAGINATION).
#
# The reader pages a Discussion's comments 100 at a time and prints one merged
# JSON document with a `complete` flag. Cases below use ~2.5 KB comments so a
# single page is ~260 KB, past Linux's 128 KiB cap on one environment string
# (the cap the old page-merge code tripped over). `gh` is replaced by
# tests/helpers/mock_gh_discussion.py; nothing here touches GitHub.
#
# Run under `set -euo pipefail`, like merge-and-hook.sh runs the hook.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
READER="$REPO_ROOT/scripts/lib/read_discussion.py"
HELPER="$SCRIPT_DIR/helpers/mock_gh_discussion.py"
# shellcheck source=tests/helpers/assert.sh
source "$SCRIPT_DIR/helpers/assert.sh"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

MOCK_BIN="$WORK/bin"
mkdir -p "$MOCK_BIN"
printf '#!/usr/bin/env bash\nexec python3 %q "$@"\n' "$HELPER" > "$MOCK_BIN/gh"
chmod +x "$MOCK_BIN/gh"

# read_case <pages-dir> [extra reader args...] - runs the reader against the
# mock and leaves the document in $DOC and the exit status in $RC.
read_case() {
  local pages="$1"; shift
  set +e
  DOC=$(PATH="$MOCK_BIN:$PATH" MOCK_PAGES_DIR="$pages" MOCK_GH_LOG="$WORK/gh.log" \
    MOCK_FAIL_PAGE="${MOCK_FAIL_PAGE:-}" MOCK_BAD_PAGE="${MOCK_BAD_PAGE:-}" \
    MOCK_NULL_CURSOR="${MOCK_NULL_CURSOR:-}" MOCK_DISC_BODY="spec body" \
    python3 "$READER" 7 --repo fulcrumaxe/cloud "$@" 2>/dev/null)
  RC=$?
  set -e
}

# field <python expression over d> - one value out of $DOC (via stdin).
field() {
  printf '%s' "$DOC" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"
}

# ── complete reads, over 100 and over 200 comments ─────────────────────────
for total in 142 250; do
  pages="$WORK/pages-$total"
  python3 "$HELPER" make-pages "$pages" "$total" "LAST-COMMENT-$total"
  size=$(wc -c < "$pages/page-1.json")
  _assert_eq "($total) fixture page 1 is over 128 KiB" "yes" "$([[ "$size" -gt 131072 ]] && echo yes || echo no)"
  read_case "$pages"
  _assert_eq "($total) reader exits 0" "0" "$RC"
  _assert_eq "($total) complete is true" "True" "$(field "d['complete']")"
  _assert_eq "($total) every comment is present" "$total" "$(field "len(d['comments']['nodes'])")"
  _assert_eq "($total) last page's comment is last" "LAST-COMMENT-$total" "$(field "d['comments']['nodes'][-1]['body']")"
  _assert_eq "($total) hasNextPage is false at the end" "False" "$(field "d['comments']['pageInfo']['hasNextPage']")"
  _assert_eq "($total) body and id survive" "spec body D_kwMockDisc" "$(field "d['body'] + ' ' + d['id']")"
done

# ── every incomplete shape reports complete false AND hasNextPage true ─────
pages="$WORK/pages-250"
MOCK_FAIL_PAGE=2 read_case "$pages"
_assert_eq "(page 2 fails) complete is false" "False" "$(field "d['complete']")"
_assert_eq "(page 2 fails) hasNextPage forced true" "True" "$(field "d['comments']['pageInfo']['hasNextPage']")"
_assert_eq "(page 2 fails) page 1 comments kept" "100" "$(field "len(d['comments']['nodes'])")"

MOCK_BAD_PAGE=3 read_case "$pages"
_assert_eq "(page 3 unparsable) complete is false" "False" "$(field "d['complete']")"
_assert_eq "(page 3 unparsable) hasNextPage forced true" "True" "$(field "d['comments']['pageInfo']['hasNextPage']")"

MOCK_FAIL_PAGE=1 read_case "$pages"
_assert_eq "(page 1 fails) reader still prints a document" "0" "$RC"
_assert_eq "(page 1 fails) complete is false" "False" "$(field "d['complete']")"
_assert_eq "(page 1 fails) no id, so callers can tell nothing was read" "" "$(field "d['id']")"

# hasNextPage true with a null endCursor: nothing to follow, must not be
# reported as complete.
MOCK_NULL_CURSOR=1 read_case "$pages"
_assert_eq "(null cursor) complete is false" "False" "$(field "d['complete']")"
_assert_eq "(null cursor) hasNextPage stays true" "True" "$(field "d['comments']['pageInfo']['hasNextPage']")"

# ── flags and usage ────────────────────────────────────────────────────────
: > "$WORK/gh.log"
read_case "$WORK/pages-142"
_assert_eq "default query does not ask for authors" "0" "$(grep -c 'author' "$WORK/gh.log" || true)"
: > "$WORK/gh.log"
read_case "$WORK/pages-142" --with-authors
_assert_eq "--with-authors asks for author, createdAt and url" "yes" \
  "$(grep -q 'author { login } createdAt url' "$WORK/gh.log" && echo yes || echo no)"

set +e
python3 "$READER" not-a-number --repo fulcrumaxe/cloud >/dev/null 2>&1
RC=$?
set -e
_assert_eq "non-numeric discussion number is a usage error" "2" "$RC"
set +e
python3 "$READER" 7 --repo 'bad repo";x' >/dev/null 2>&1
RC=$?
set -e
_assert_eq "malformed repo slug is a usage error" "2" "$RC"

# ── grep test: no Discussion text through the environment or argv ──────────
# Scans every shell script under scripts/. Flags (a) the retired names, (b) an
# environment read whose NAME says it carries Discussion JSON/text, and (c) an
# interpreter (python3/node/jq) handed a Discussion-payload variable as an
# argument, or given one as a VAR="$payload" prefix. Comment lines are
# skipped. Scope note: outbound writes (`gh ... -f body=...` posting OUR
# comment) are not reads of Discussion text and are not covered.
HITS=$(python3 - "$REPO_ROOT" <<'PY'
import glob, os, re, sys
root = sys.argv[1]
payload = (r"(UPDATED_BODY|CURRENT_BODY|ESCAPED_BODY|DISC_DATA|DISC_BODY|SPEC_COMMENTS_TEXT|SPEC_TEXT|"
           r"disc_data|disc_body|comments_text|spec_text|_DISC_PAGE_DATA|COMMENT_BODY|comment_body|PAGE_DATA)")
retired = re.compile(r"DISC_PREV|DISC_NEXT|RESOLVE_SPEC_TEXT_PAGE_JSON")
env_read = re.compile(r"os\.environ(\.get)?\W+\w*(DISC|DISCUSSION|COMMENT|COMMENTS|SPEC)\w*(JSON|DATA|TEXT|BODY)[\"']")
argv_use = re.compile(r"\b(python3?|node|jq)\b[^|]*\$\{?" + payload + r"\b")
env_prefix = re.compile(r"\b[A-Za-z_][A-Za-z0-9_]*=\"?\$\{?" + payload + r"\}?\"?\s+(python3?|node|jq|bash)\b")
for path in sorted(glob.glob(os.path.join(root, "scripts", "**", "*.sh"), recursive=True)):
    for n, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        if line.lstrip().startswith("#"):
            continue
        if retired.search(line) or env_read.search(line) or argv_use.search(line) or env_prefix.search(line):
            print("%s:%d: %s" % (os.path.relpath(path, root), n, line.strip()[:160]))
PY
)
_assert_eq "no script passes Discussion text through env or argv" "" "$HITS"
[[ -z "$HITS" ]] || echo "$HITS"

summary
