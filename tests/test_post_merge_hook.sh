#!/usr/bin/env bash
# tests/test_post_merge_hook.sh - early close and corrections.
#
# Runs the REAL scripts/post-merge-hook.sh end to end (not a paste, not a
# reimplementation — see scripts/lib/auto-pull-step.sh's own header for why
# that distinction matters: a pasted copy sat unresynced through 37 commits
# and ended up testing removed behaviour) against a throwaway scratch repo,
# with `gh` replaced by a PATH stub that logs every invocation, and a
# scratch AUTONOMOUS_TEAM_STATE_DIR so nothing here ever touches this
# worktree's own state or the operator's real GitHub data.
#
# Proves these behaviours at the hub-file level:
#   (a) a PR merged WITHOUT --discussion is auto-detected but does not count
#       toward planned_prs or close anything — one informational line
#       instead.
#   (b) an explicit --discussion merge still closes normally (unaffected).
#   (c) a trusted `## Correction C<n>` comment that lowers planned_prs BELOW
#       the body's declared count is honored end to end — the Discussion
#       closes once the corrected (lower) merge count is reached, something
#       the pre-existing body/comment maximum rule could never produce on
#       its own (max(5, 2) is 5, not 2). The identical comment from an
#       UNTRUSTED author is ignored — the body's higher count still governs
#       and the Discussion holds open.
#
# Run under `set -euo pipefail`, the same discipline merge-and-hook.sh runs
# `bash post-merge-hook.sh ...` under (scripts/merge-and-hook.sh:82,672) —
# every setup step below either succeeds or is explicitly guarded, so a
# genuine new failure in the hook is what would abort this script, not test
# plumbing.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

_assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $label"
    echo "      expected to contain: '$needle'"
    echo "------ full text ------"
    echo "$haystack"
    echo "------------------------"
  fi
}

_assert_not_contains() {
  local label="$1" needle="$2" haystack="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    PASS=$((PASS + 1))
  else
    FAIL=$((FAIL + 1))
    echo "FAIL: $label"
    echo "      expected NOT to contain: '$needle'"
    echo "------ full text ------"
    echo "$haystack"
    echo "------------------------"
  fi
}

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

# ── Build a throwaway repo tree that carries the REAL, current scripts/ and
#    fx_engine/ trees (copied, not pasted) — this is what lets REPO_ROOT
#    resolve away from the operator's checkout (auto_pull_step's own reason
#    for taking repo_root as an argument applies identically to the hub
#    script that calls it: it derives REPO_ROOT from its own location).
WORK="$(mktemp -d)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

SCRATCH_REPO="$WORK/scratch-repo"
mkdir -p "$SCRATCH_REPO"
cp -r "$REPO_ROOT/scripts" "$SCRATCH_REPO/scripts"
cp -r "$REPO_ROOT/fx_engine" "$SCRATCH_REPO/fx_engine"
git -C "$SCRATCH_REPO" init -q -b main
git -C "$SCRATCH_REPO" config user.email test@example.invalid
git -C "$SCRATCH_REPO" config user.name "Test Runner"
git -C "$SCRATCH_REPO" add -A
git -C "$SCRATCH_REPO" commit -q -m init

HOOK_SCRIPT="$SCRATCH_REPO/scripts/post-merge-hook.sh"

# ── Mock gh: logs every invocation, then answers the specific query shapes
#    this hook (and the libraries it sources) issue. Unmatched calls are a
#    silent, harmless no-op — the same "catch-all: allow other gh calls to
#    succeed silently" convention scripts/test-post-merge-hook-autoclose.sh
#    already uses, extended to cover every shape this fuller run reaches.
MOCK_BIN_DIR="$WORK/bin"
mkdir -p "$MOCK_BIN_DIR"
cat > "$MOCK_BIN_DIR/gh" <<'MOCK_GH'
#!/usr/bin/env bash
ARGS="$*"
if [[ -n "${MOCK_GH_LOG:-}" ]]; then
  printf '%s\n' "$ARGS" >> "$MOCK_GH_LOG"
fi

# gh pr view <PR> --repo ... --json body --jq '.body'
if [[ "$1 $2" == "pr view" && "$ARGS" == *"--json body"* ]]; then
  printf '%s' "${MOCK_PR_BODY:-}"
  exit 0
fi

# gh pr view <PR> --repo ... --json mergedAt --jq '.mergedAt'
if [[ "$1 $2" == "pr view" && "$ARGS" == *"--json mergedAt"* ]]; then
  printf '%s' "${MOCK_PR_MERGED_AT:-2026-02-24T21:00:00Z}"
  exit 0
fi

# gh pr view <PR> --json files --jq '...CLAUDE.md...'  (tmux_reload_flag)
if [[ "$1 $2" == "pr view" && "$ARGS" == *"--json files"* && "$ARGS" == *"CLAUDE.md"* ]]; then
  printf '0'
  exit 0
fi

# gh pr view <PR> --json files --jq '...dashboard/...'  (browser_tour_queue)
if [[ "$1 $2" == "pr view" && "$ARGS" == *"--json files"* && "$ARGS" == *"dashboard/"* ]]; then
  printf ''
  exit 0
fi

# gh pr view <PR> --json createdAt --jq '.createdAt'  (stats_metrics)
if [[ "$1 $2" == "pr view" && "$ARGS" == *"--json createdAt"* ]]; then
  printf '%s' "${MOCK_PR_CREATED_AT:-2026-02-24T18:00:00Z}"
  exit 0
fi

if [[ "$1 $2" == "pr view" ]]; then
  printf ''
  exit 0
fi

if [[ "$1 $2" == "pr list" ]]; then
  printf '0'
  exit 0
fi

# gh api repos/<slug>/collaborators?permission=push --paginate
if [[ "$1" == "api" && "$2" == *"/collaborators"* ]]; then
  printf ''
  exit 1
fi

# gh api repos/<slug>/issues/<pr>/timeline ...
if [[ "$1" == "api" && "$2" == */timeline ]]; then
  if [[ "$ARGS" == *"code-review-needs-fix"* ]]; then
    printf '0'
  else
    printf ''
  fi
  exit 0
fi

if [[ "$1 $2" == "api graphql" ]]; then
  # DISC_DATA fetch (id/body/comments) — the primary per-Discussion query.
  if [[ "$ARGS" == *"comments(first:100"* ]]; then
    # MOCK_DISC_PAGES_DIR (optional): page-N.json files hold each page's
    # comment nodes; an after:"cursor-N" clause selects page N+1, and every
    # page but the last reports hasNextPage with endCursor cursor-<page>.
    python3 -c '
import json, os, re, sys
args = sys.argv[1]
pages_dir = os.environ.get("MOCK_DISC_PAGES_DIR", "")
if pages_dir:
    total = len([f for f in os.listdir(pages_dir) if f.startswith("page-")])
    m = re.search(r"after:.?\"cursor-(\d+)", args)
    page = int(m.group(1)) + 1 if m else 1
    if os.environ.get("MOCK_DISC_FAIL_PAGE") == str(page):
        sys.exit(1)  # page fetch fails: no output, non-zero
    if os.environ.get("MOCK_DISC_BAD_PAGE") == str(page):
        print("not json")  # parses as nothing the merge can use
        sys.exit(0)
    if os.environ.get("MOCK_DISC_ENDLESS") == "1":
        total = page + 1  # never reaches the last page
    if os.environ.get("MOCK_DISC_ENDLESS") == "1" and page > 1:
        nodes = []
    else:
        nodes = json.load(open(os.path.join(pages_dir, "page-%d.json" % page)))
    pi = {"hasNextPage": page < total, "endCursor": "cursor-%d" % page}
    if os.environ.get("MOCK_DISC_NULL_CURSOR") == "1":
        pi = {"hasNextPage": True, "endCursor": None}  # more pages, no cursor
else:
    nodes = json.loads(os.environ.get("MOCK_DISC_COMMENTS_JSON", "[]"))
    pi = {"hasNextPage": False}
print(json.dumps({
    "id": os.environ.get("MOCK_DISC_ID", ""),
    "body": os.environ.get("MOCK_DISC_BODY", ""),
    "comments": {"pageInfo": pi, "nodes": nodes},
}))
' "$ARGS"
    exit 0
  fi

  # Last-comment de-dup check for the hold-reason comment.
  if [[ "$ARGS" == *"comments(last:1)"* ]]; then
    printf ''
    exit 0
  fi

  if [[ "$ARGS" == *"closeDiscussion(input:"* ]]; then
    printf '{"data":{"closeDiscussion":{"discussion":{"id":"mock","closed":true}}}}'
    exit 0
  fi

  if [[ "$ARGS" == *"updateDiscussion(input:"* ]]; then
    printf '{"data":{"updateDiscussion":{"discussion":{"id":"mock"}}}}'
    exit 0
  fi

  if [[ "$ARGS" == *"addDiscussionComment(input:"* ]]; then
    printf '{"data":{"addDiscussionComment":{"comment":{"id":"mock"}}}}'
    exit 0
  fi

  if [[ "$ARGS" == *"{ createdAt } }"* ]]; then
    printf '%s' "${MOCK_DISC_CREATED_AT:-2026-09-01T00:00:00Z}"
    exit 0
  fi

  if [[ "$ARGS" == *"{ title } }"* ]]; then
    printf ''
    exit 0
  fi

  if [[ "$ARGS" == *"{ body } }"* ]]; then
    printf '%s' "${MOCK_DISC_BODY:-}"
    exit 0
  fi

  if [[ "$ARGS" == *"label(name:"* ]]; then
    printf '{"data":{"repository":{"label":null}}}'
    exit 0
  fi

  if [[ "$ARGS" == *"addLabelsToLabelable(input:"* || "$ARGS" == *"removeLabelsFromLabelable(input:"* ]]; then
    printf '{"data":{}}'
    exit 0
  fi

  # Validation query: { discussion(number:N) { id } } — the only shape with
  # this exact single-field body.
  if [[ "$ARGS" == *"{ id } }"* ]]; then
    DISC_NUM=$(echo "$ARGS" | grep -oE 'discussion\(number:[0-9]+\)' | grep -oE '[0-9]+' | head -1)
    if [[ -n "$DISC_NUM" ]] && echo " ${MOCK_DISC_IDS:-} " | grep -q " ${DISC_NUM} "; then
      printf 'mock_disc_node_id_%s' "$DISC_NUM"
    else
      printf 'null'
    fi
    exit 0
  fi

  # Unmatched graphql shape: harmless empty success.
  printf ''
  exit 0
fi

# Catch-all: gh issue list/comment/create/close, gh label create, etc.
exit 0
MOCK_GH
chmod +x "$MOCK_BIN_DIR/gh"

# ── run_hook <case-name> <pr> <discussion-or-empty> -----------------------
# Sets (globals, read immediately after calling):
#   HOOK_OUT   combined stdout+stderr
#   HOOK_RC    exit code
#   HOOK_LOG   path to this case's gh call log
run_hook() {
  local case_name="$1" pr="$2" discussion="${3:-}"
  local state_dir="$WORK/state-$case_name"
  local event_dir="$WORK/hook-events-$case_name"
  local gh_log="$WORK/gh-log-$case_name"
  mkdir -p "$state_dir" "$event_dir"
  : > "$gh_log"

  local -a extra=()
  [[ -n "$discussion" ]] && extra+=(--discussion "$discussion")

  set +e
  # From the fixture's own folder: the hook takes its project from where it is
  # run, and its pull step must never touch the checkout under test.
  HOOK_OUT=$(
    cd "$SCRATCH_REPO" || exit 1
    unset FX_PROJECT_ROOT FX_ENGINE_DIR CLAUDE_PROJECT_DIR AUTONOMOUS_TEAM_REPO_ROOT
    PATH="$MOCK_BIN_DIR:$PATH" \
    AUTONOMOUS_TEAM_STATE_DIR="$state_dir" \
    HOOK_EVENT_DIR="$event_dir" \
    AUTONOMOUS_TEAM_REPO="example/project" \
    AUTONOMOUS_TEAM_BOT_ACCOUNT="mock-bot" \
    PR_PLANE_RESOLVE_OVERRIDE_NAME="code" \
    PR_PLANE_RESOLVE_OVERRIDE_REPO="${HOOK_PR_REPO:-example/project}" \
    MOCK_GH_LOG="$gh_log" \
    MOCK_PR_BODY="${MOCK_PR_BODY:-}" \
    MOCK_DISC_IDS="${MOCK_DISC_IDS:-}" \
    MOCK_DISC_ID="${MOCK_DISC_ID:-}" \
    MOCK_DISC_BODY="${MOCK_DISC_BODY:-}" \
    MOCK_DISC_COMMENTS_JSON="${MOCK_DISC_COMMENTS_JSON:-[]}" \
    MOCK_DISC_PAGES_DIR="${MOCK_DISC_PAGES_DIR:-}" \
    MOCK_DISC_FAIL_PAGE="${MOCK_DISC_FAIL_PAGE:-}" \
    MOCK_DISC_BAD_PAGE="${MOCK_DISC_BAD_PAGE:-}" \
    MOCK_DISC_ENDLESS="${MOCK_DISC_ENDLESS:-}" \
    MOCK_DISC_NULL_CURSOR="${MOCK_DISC_NULL_CURSOR:-}" \
    bash "$HOOK_SCRIPT" --pr "$pr" --plane code "${extra[@]}" --event-id "test-${case_name}-${pr}" \
    2>&1
  )
  HOOK_RC=$?
  set -e
  HOOK_LOG="$gh_log"
}

_pr_state() {
  local pr="$1" state_dir="$2"
  AUTONOMOUS_TEAM_STATE_DIR="$state_dir" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" get "$pr" --repo "example/project" 2>/dev/null || echo "null"
}

# ══════════════════════════════════════════════════════════════════════════
# Case (a): auto-detect, no --discussion — must not count or close
# ══════════════════════════════════════════════════════════════════════════
MOCK_PR_BODY="Closes D#904"
MOCK_DISC_IDS="904"
MOCK_DISC_BODY="planned_prs: 1"
MOCK_DISC_COMMENTS_JSON="[]"
run_hook "a" 200 ""

_assert_eq "(a) hook exits 0" "0" "$HOOK_RC"
_assert_contains "(a) stdout names the not-counted reason" "not counted toward planned_prs" "$HOOK_OUT"
_assert_not_contains "(a) gh log has no closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"
_assert_not_contains "(a) gh log has no updateDiscussion call" "updateDiscussion" "$(cat "$HOOK_LOG")"
_assert_not_contains "(a) gh log has no addDiscussionComment call" "addDiscussionComment" "$(cat "$HOOK_LOG")"
PR_STATE_A=$(_pr_state 200 "$WORK/state-a")
_assert_eq "(a) pr_state for PR 200 stays null (never recorded)" "null" "$PR_STATE_A"

# ══════════════════════════════════════════════════════════════════════════
# Case (b): explicit --discussion, body declares 1 -> still closes
# ══════════════════════════════════════════════════════════════════════════
MOCK_PR_BODY="Closes D#905"
MOCK_DISC_IDS="905"
MOCK_DISC_ID="mock_disc_node_id_905"
MOCK_DISC_BODY="planned_prs: 1"
MOCK_DISC_COMMENTS_JSON="[]"
run_hook "b" 201 "905"

_assert_eq "(b) hook exits 0" "0" "$HOOK_RC"
_assert_contains "(b) gh log contains a closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"

# ══════════════════════════════════════════════════════════════════════════
# Case (c): explicit --discussion, body declares 5, a TRUSTED correction
# lowers it to 2, 2 total merges recorded -> close.
#
# The pre-existing body/comment maximum rule alone can never produce this:
# max(5, 2) is 5, which would still need a 3rd merge. Closing here is only
# possible if the CORRECTION_OVERRIDE plumbing (DISC_DATA's comment
# author/createdAt/url -> planned_prs_correction.py -> CORRECTION_OVERRIDE
# -> discussion_close_decision's 5th argument) is actually wired end to
# end — not just correct at the unit level in
# tests/test_discussion_close_guard.sh and
# scripts/tests/test_planned_prs_correction.py.
# ══════════════════════════════════════════════════════════════════════════
MOCK_PR_BODY="Closes D#906"
MOCK_DISC_IDS="906"
MOCK_DISC_ID="mock_disc_node_id_906"
MOCK_DISC_BODY="planned_prs: 5"
MOCK_DISC_COMMENTS_JSON=$(python3 -c "
import json
print(json.dumps([{
    'body': '## Correction C1\nplanned_prs: 2\n',
    'author': {'login': 'mock-bot'},
    'createdAt': '2026-02-24T21:00:00Z',
    'url': 'https://github.com/example/project/discussions/906#discussioncomment-1',
}]))
")

STATE_C="$WORK/state-c"
mkdir -p "$STATE_C"
# Pre-seed one prior recorded merge against D#906 before this PR's own merge
# — 2 total once the hook records this run's own PR 202, matching the
# corrected (not the body's) count.
AUTONOMOUS_TEAM_STATE_DIR="$STATE_C" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  init 199 --discussion 906 --repo "example/project" >/dev/null
AUTONOMOUS_TEAM_STATE_DIR="$STATE_C" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  set 199 --field "merged=true" --repo "example/project" >/dev/null

run_hook "c" 202 "906"

_assert_eq "(c) hook exits 0" "0" "$HOOK_RC"
_assert_contains "(c) gh log contains a closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"
_assert_contains "(c) stdout names the correction as the source" "source: correction" "$HOOK_OUT"

# ══════════════════════════════════════════════════════════════════════════
# Case (c2): identical shape, but the correction comment's author is
# UNTRUSTED -> the override never qualifies, the body's higher count (5)
# still governs, and the Discussion holds open at "2 of 5" instead of
# closing.
# ══════════════════════════════════════════════════════════════════════════
MOCK_PR_BODY="Closes D#907"
MOCK_DISC_IDS="907"
MOCK_DISC_ID="mock_disc_node_id_907"
MOCK_DISC_BODY="planned_prs: 5"
MOCK_DISC_COMMENTS_JSON=$(python3 -c "
import json
print(json.dumps([{
    'body': '## Correction C1\nplanned_prs: 2\n',
    'author': {'login': 'untrusted-outsider'},
    'createdAt': '2026-02-24T21:00:00Z',
    'url': 'https://github.com/example/project/discussions/907#discussioncomment-1',
}]))
")

STATE_C2="$WORK/state-c2"
mkdir -p "$STATE_C2"
AUTONOMOUS_TEAM_STATE_DIR="$STATE_C2" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  init 299 --discussion 907 --repo "example/project" >/dev/null
AUTONOMOUS_TEAM_STATE_DIR="$STATE_C2" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  set 299 --field "merged=true" --repo "example/project" >/dev/null

run_hook "c2" 302 "907"

_assert_eq "(c2) hook exits 0" "0" "$HOOK_RC"
_assert_not_contains "(c2) gh log has no closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"
_assert_contains "(c2) hold comment/log shows 2 of 5" "2 of 5" "$HOOK_OUT"

# ══════════════════════════════════════════════════════════════════════════
# Case (d): the Discussion has 3 pages of comments; the governing (latest)
# trusted Correction lowering planned_prs 5 -> 2 sits on page 3 only. A hook
# that read just page 1 would hold open at "2 of 5"; paginating sees the
# correction and closes.
# ══════════════════════════════════════════════════════════════════════════
MOCK_PR_BODY="Closes D#908"
MOCK_DISC_IDS="908"
MOCK_DISC_ID="mock_disc_node_id_908"
MOCK_DISC_BODY="planned_prs: 5"
PAGES_D="$WORK/pages-d"
mkdir -p "$PAGES_D"
python3 - "$PAGES_D" <<'PY'
import json, sys
d = sys.argv[1]
def filler(n, start):
    return [{'body': 'filler %d' % (start + i), 'author': {'login': 'someone'},
             'createdAt': '2026-09-01T00:00:00Z', 'url': 'u%d' % (start + i)} for i in range(n)]
json.dump(filler(100, 0), open(d + '/page-1.json', 'w'))
json.dump(filler(100, 100), open(d + '/page-2.json', 'w'))
json.dump([{'body': '## Correction C1\nplanned_prs: 2\n', 'author': {'login': 'mock-bot'},
            'createdAt': '2026-02-24T21:00:00Z',
            'url': 'https://github.com/example/project/discussions/908#discussioncomment-1'}],
          open(d + '/page-3.json', 'w'))
PY
MOCK_DISC_PAGES_DIR="$PAGES_D"

STATE_D="$WORK/state-d"
mkdir -p "$STATE_D"
AUTONOMOUS_TEAM_STATE_DIR="$STATE_D" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  init 399 --discussion 908 --repo "example/project" >/dev/null
AUTONOMOUS_TEAM_STATE_DIR="$STATE_D" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
  set 399 --field "merged=true" --repo "example/project" >/dev/null

run_hook "d" 402 "908"
MOCK_DISC_PAGES_DIR=""

_assert_eq "(d) hook exits 0" "0" "$HOOK_RC"
_assert_contains "(d) gh log followed the cursor to page 3" 'cursor-2' "$(cat "$HOOK_LOG")"
_assert_contains "(d) page-3 correction closes the Discussion" "closeDiscussion" "$(cat "$HOOK_LOG")"
_assert_contains "(d) stdout names the correction as the source" "source: correction" "$HOOK_OUT"
_assert_not_contains "(d) no truncation warning" "pagination did not reach the end" "$HOOK_OUT"

# ══════════════════════════════════════════════════════════════════════════
# Cases (e)/(f)/(g): the comment read is INCOMPLETE. Page 1 carries a
# Correction planned_prs: 2 and 2 merges are recorded, so a partial read
# would close; the governing Correction (planned_prs: 5) lives on page 3.
#   (e) page 2 fails to load       (f) page 2 is unparsable (merge fails)
#   (g) paging never ends (page cap)
# In every one the hook must HOLD: no closeDiscussion, loud warning.
# ══════════════════════════════════════════════════════════════════════════
PAGES_E="$WORK/pages-e"
mkdir -p "$PAGES_E"
python3 - "$PAGES_E" <<'PY'
import json, sys
d = sys.argv[1]
def corr(n, v, ts):
    return {'body': '## Correction C%d\nplanned_prs: %d\n' % (n, v), 'author': {'login': 'mock-bot'},
            'createdAt': ts, 'url': 'https://github.com/example/project/discussions/1#c%d' % n}
json.dump([corr(1, 2, '2026-02-24T21:00:00Z')], open(d + '/page-1.json', 'w'))
json.dump([{'body': 'filler', 'author': {'login': 'someone'}, 'createdAt': '2026-02-25T00:00:00Z', 'url': 'u'}], open(d + '/page-2.json', 'w'))
json.dump([corr(2, 5, '2026-02-26T21:00:00Z')], open(d + '/page-3.json', 'w'))
PY

run_incomplete() {
  local tag="$1" pr="$2" disc="$3"
  MOCK_PR_BODY="Closes D#$disc"
  MOCK_DISC_IDS="$disc"
  MOCK_DISC_ID="mock_disc_node_id_$disc"
  MOCK_DISC_BODY="planned_prs: 5"
  MOCK_DISC_PAGES_DIR="${INCOMPLETE_PAGES_DIR:-$PAGES_E}"
  local st="$WORK/state-$tag"
  mkdir -p "$st"
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    init "$((pr - 1))" --discussion "$disc" --repo "example/project" >/dev/null
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    set "$((pr - 1))" --field "merged=true" --repo "example/project" >/dev/null
  run_hook "$tag" "$pr" "$disc"
  MOCK_DISC_PAGES_DIR=""
  _assert_eq "($tag) hook exits 0" "0" "$HOOK_RC"
  _assert_not_contains "($tag) gh log has no closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"
  _assert_not_contains "($tag) hook does not announce a close" "Closing Discussion" "$HOOK_OUT"
  _assert_contains "($tag) loud incomplete-read warning" "comment read was incomplete" "$HOOK_OUT"
  _assert_contains "($tag) hold reason says left open" "Not closing Discussion #$disc: the comment read was incomplete" "$HOOK_OUT"
}

MOCK_DISC_FAIL_PAGE=2 run_incomplete "e" 502 109
MOCK_DISC_BAD_PAGE=2 run_incomplete "f" 602 110
# (g): only page 1 exists on disk; the mock then serves empty pages forever
# with hasNextPage true, so the 50-page cap is what ends the loop.
PAGES_G="$WORK/pages-g"
mkdir -p "$PAGES_G"
cp "$PAGES_E/page-1.json" "$PAGES_G/page-1.json"
INCOMPLETE_PAGES_DIR="$PAGES_G" MOCK_DISC_ENDLESS=1 run_incomplete "g" 702 111

# (h): page 1 says hasNextPage is true but hands back a null endCursor, so
# the loop has nothing to follow and exits on its empty-cursor break with the
# read still unfinished. Only the end-of-loop hasNextPage re-check flags that
# as partial; without it the page-1 Correction (2) plus the recorded merges
# would close the Discussion.
INCOMPLETE_PAGES_DIR="$PAGES_G" MOCK_DISC_NULL_CURSOR=1 run_incomplete "h" 802 112

# ══════════════════════════════════════════════════════════════════════════
# Cases (i)/(ii): LARGE pages. Every filler comment body is ~2.5 KB, so one
# 100-comment page is ~260 KB of JSON, well over Linux's 128 KiB cap on a
# single environment string. The old merge handed each page to python
# through an environment variable, so the exec failed (E2BIG) on page 2,
# the hook logged "could not be merged" and held the Discussion open forever
# The governing Correction (planned_prs: 2,
# body says 5) is the only planned_prs line in the Discussion and sits on the
# LAST page, and 2 merges are recorded, so the Discussion closes only if the
# whole read succeeded and the last page's value was seen.
#   (i) 142 comments = 2 pages       (ii) 250 comments = 3 pages
# ══════════════════════════════════════════════════════════════════════════
make_large_pages() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
d, total, disc = sys.argv[1], int(sys.argv[2]), sys.argv[3]
pad = "lorem ipsum dolor sit amet " * 95  # ~2.5 KB, no planned_prs line
nodes = []
for i in range(total - 1):
    nodes.append({'body': 'filler %d %s' % (i, pad), 'author': {'login': 'someone'},
                  'createdAt': '2026-09-01T00:00:00Z', 'url': 'u%d' % i})
nodes.append({'body': '## Correction C1\nplanned_prs: 2\n', 'author': {'login': 'mock-bot'},
              'createdAt': '2026-02-24T21:00:00Z',
              'url': 'https://github.com/example/project/discussions/%s#discussioncomment-1' % disc})
for n in range(0, total, 100):
    json.dump(nodes[n:n + 100], open('%s/page-%d.json' % (d, n // 100 + 1), 'w'))
PY
}

run_large() {
  local tag="$1" pr="$2" disc="$3" total="$4" last_cursor="$5"
  local pages="$WORK/pages-$tag"
  mkdir -p "$pages"
  make_large_pages "$pages" "$total" "$disc"
  local biggest
  biggest=$(wc -c < "$pages/page-1.json")
  _assert_eq "($tag) fixture page 1 is over 128 KiB" "yes" "$([[ "$biggest" -gt 131072 ]] && echo yes || echo no)"
  MOCK_PR_BODY="Closes D#$disc"
  MOCK_DISC_IDS="$disc"
  MOCK_DISC_ID="mock_disc_node_id_$disc"
  MOCK_DISC_BODY="planned_prs: 5"
  MOCK_DISC_PAGES_DIR="$pages"
  local st="$WORK/state-$tag"
  mkdir -p "$st"
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    init "$((pr - 1))" --discussion "$disc" --repo "example/project" >/dev/null
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    set "$((pr - 1))" --field "merged=true" --repo "example/project" >/dev/null
  run_hook "$tag" "$pr" "$disc"
  MOCK_DISC_PAGES_DIR=""
  _assert_eq "($tag) hook exits 0" "0" "$HOOK_RC"
  _assert_contains "($tag) gh log followed the cursor to the last page" "$last_cursor" "$(cat "$HOOK_LOG")"
  _assert_not_contains "($tag) no incomplete-read warning" "comment read was incomplete" "$HOOK_OUT"
  _assert_not_contains "($tag) no merge failure" "could not be merged" "$HOOK_OUT"
  _assert_contains "($tag) last-page correction closes the Discussion" "closeDiscussion" "$(cat "$HOOK_LOG")"
  _assert_contains "($tag) resolution came from the last page's correction" "source: correction" "$HOOK_OUT"
}

run_large "i" 902 113 142 'cursor-1'
run_large "ii" 1002 114 250 'cursor-2'

# ══════════════════════════════════════════════════════════════════════════
# Case (j): trusted comments C1 (4, anchored), a scope note (9 anchored under
# another heading) and C3 (9 restated in prose), neither of which counts, and C4
# ("Correction C4", anchored 9, the latest), plus merges recorded on BOTH
# planes: two private-plane rows
# and three code-plane rows. The comment must say 34 (the latest correction),
# and 6 merges (5 seeded + this PR) whichever plane this PR merges on.
# The code plane is a fixture slug set through the scratch repo's config.json;
# nothing here touches the real repo.
# ══════════════════════════════════════════════════════════════════════════
CODE_FIXTURE_REPO="fixture-owner/fixture-code"
mkdir -p "$SCRATCH_REPO/.autonomous-team"
printf '{"repo": "example/project", "code_repo": "%s"}\n' "$CODE_FIXTURE_REPO" > "$SCRATCH_REPO/.autonomous-team/config.json"

run_two_planes() {
  local tag="$1" pr="$2" disc="$3" pr_repo="$4"
  MOCK_PR_BODY="Closes D#${disc}"
  MOCK_DISC_IDS="$disc"
  MOCK_DISC_ID="mock_disc_node_id_${disc}"
  MOCK_DISC_BODY="planned_prs: 4"
  MOCK_DISC_COMMENTS_JSON=$(python3 -c "
import json
def c(body, ts, n):
    return {'body': body, 'author': {'login': 'mock-bot'}, 'createdAt': ts,
            'url': 'https://github.com/example/project/discussions/1#discussioncomment-%d' % n}
print(json.dumps([
    c('## Correction C1 (PM): all items\\nplanned_prs: 4\\n', '2026-03-10T12:00:00Z', 1),
    c('## Scope note\\nThis comment is a numbered correction (C2).\\n\\nplanned_prs: 9\\n', '2026-03-24T13:00:00Z', 2),
    c('## Correction C3 (PM): a table\\nNothing else in C2 changes. \`planned_prs: 9\` stands.\\n', '2026-03-24T14:00:00Z', 3),
    c('## Correction C4 (PM): the count\\nplanned_prs: 9\\n', '2026-03-25T09:00:00Z', 4),
]))
")
  local st="$WORK/state-$tag"
  mkdir -p "$st"
  local n
  for n in 11 12; do
    AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
      init "$n" --discussion "$disc" --repo "example/project" >/dev/null
    AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
      set "$n" --field "merged=true" --repo "example/project" >/dev/null
  done
  for n in 21 22 23; do
    AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
      init "$n" --discussion "$disc" --repo "$CODE_FIXTURE_REPO" >/dev/null
    AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
      set "$n" --field "merged=true" --repo "$CODE_FIXTURE_REPO" >/dev/null
  done
  # a same-numbered row for a DIFFERENT discussion must not be counted
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    init 24 --discussion 999 --repo "$CODE_FIXTURE_REPO" >/dev/null
  AUTONOMOUS_TEAM_STATE_DIR="$st" python3 "$SCRATCH_REPO/fx_engine/pr_state.py" \
    set 24 --field "merged=true" --repo "$CODE_FIXTURE_REPO" >/dev/null

  HOOK_PR_REPO="$pr_repo" run_hook "$tag" "$pr" "$disc"

  _assert_eq "($tag) hook exits 0" "0" "$HOOK_RC"
  _assert_not_contains "($tag) no closeDiscussion" "closeDiscussion" "$(cat "$HOOK_LOG")"
  _assert_contains "($tag) latest correction's 9 governs" "planned_prs: 9 declared (source: correction)" "$HOOK_OUT"
  _assert_not_contains "($tag) stale C1 count is gone" "planned_prs: 4 declared" "$HOOK_OUT"
  _assert_contains "($tag) merges from both planes are counted" "6 of 9" "$HOOK_OUT"
}

run_two_planes "j1" 1600 977 "$CODE_FIXTURE_REPO"
run_two_planes "j2" 1601 978 "example/project"
rm -f "$SCRATCH_REPO/.autonomous-team/config.json"

# ══════════════════════════════════════════════════════════════════════════
# Cases (k)/(l): the mock's collaborator fetch always fails, so the trust list
# is the base only. (k) a newer trusted Correction with no readable value
# leaves an older one in force; (l) a planned_prs line from an author who
# could not be checked. Both would close on the merge count alone: both hold.
# ══════════════════════════════════════════════════════════════════════════
run_held() {
  local tag="$1" pr="$2" disc="$3"
  MOCK_PR_BODY="Closes D#$disc"
  MOCK_DISC_IDS="$disc"
  MOCK_DISC_ID="mock_disc_node_id_$disc"
  MOCK_DISC_BODY="planned_prs: 1"
  run_hook "$tag" "$pr" "$disc"
  _assert_eq "($tag) hook exits 0" "0" "$HOOK_RC"
  _assert_not_contains "($tag) gh log has no closeDiscussion call" "closeDiscussion" "$(cat "$HOOK_LOG")"
}

MOCK_DISC_COMMENTS_JSON=$(python3 -c "
import json
def c(body, ts, n):
    return {'body': body, 'author': {'login': 'mock-bot'}, 'createdAt': ts,
            'url': 'https://github.com/example/project/discussions/1#discussioncomment-%d' % n}
print(json.dumps([c('## Correction C1\\nplanned_prs: 1\\n', '2026-03-01T00:00:00Z', 1),
                  c('## Correction C2\\nplanned_prs is now three\\n', '2026-03-02T00:00:00Z', 2)]))
")
run_held "k" 1700 981
_assert_contains "(k) the hold names the unreadable comment" "discussioncomment-2" "$HOOK_OUT"

MOCK_DISC_COMMENTS_JSON=$(python3 -c "
import json
print(json.dumps([{'body': 'planned_prs: 4\\n', 'author': {'login': 'a-collaborator'},
                   'createdAt': '2026-03-01T00:00:00Z',
                   'url': 'https://github.com/example/project/discussions/1#discussioncomment-3'}]))
")
run_held "l" 1701 982
_assert_contains "(l) the hold says the author could not be checked" "could not be checked" "$HOOK_OUT"
MOCK_DISC_COMMENTS_JSON=""

# ── Summary ───────────────────────────────────────────────────────────────
echo ""
echo "Results: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
