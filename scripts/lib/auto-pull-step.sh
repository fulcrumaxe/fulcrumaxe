#!/usr/bin/env bash
# scripts/lib/auto-pull-step.sh — the auto_pull step of scripts/post-merge-hook.sh,
# lifted out as a sourceable function (D#1948).
#
# Why this exists at all: the hook computes REPO_ROOT unconditionally from its
# own location —
#
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
#
# — so there is no way to point the shipping script at a fixture repo. A test
# that ran it would fetch and pull *the operator's actual repository*. The
# previous test suite worked around that by pasting the step into a heredoc and
# running the paste; the paste then sat unresynced through 37 commits to the hook
# and ended up asserting behaviour the hook no longer had. A copy can be green
# while the code that runs after every merge is broken.
#
# Taking repo_root as an argument is the whole fix: tests source this file and
# call the shipping function against a throwaway repo pair under `mktemp -d`.
#
# repo_root is the person's own project folder, so this step only fast-forwards
# it (scripts/lib/own-folder.sh). It never switches branches and never stashes,
# moves or removes their files to get a pull through: it says what is in the way.
#
# Public contract:
#
#   auto_pull_step <repo_root>
#     0 = pulled, or already current.  The caller should mark the step done.
#     1 = declined or failed.          The caller must NOT mark the step — the
#                                      folder was left alone and a later merge
#                                      has to re-attempt it.
#     2 = fatal: repo_root is a linked worktree. The caller should exit 1
#                                      *without* marking the step.
#
# Returning a status instead of calling hook_event_mark_step in here is what
# keeps those three cases distinguishable. Step bookkeeping is the hook's job;
# this file only knows how to pull.
#
#   auto_pull_step_teamlog <message>
#     Every team-log write in this file goes through this one function. It is
#     the seam the tests need: rotate-team-log.sh is invoked by absolute path,
#     so a PATH stub does not reach it. Tests redefine this function after
#     sourcing, to capture messages into a temp file.
#
# Bash 4+, git, coreutils. No network beyond the git remote it is pointed at.

_APS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_APS_SCRIPT_DIR="$(cd "${_APS_LIB_DIR}/.." && pwd)"

# Self-contained on purpose: sourcing this file is enough, so a caller (or a
# test) does not have to know the dependency graph.
source "${_APS_LIB_DIR}/state-dir-project.sh" || return 1
# shellcheck source=scripts/lib/own-folder.sh
source "${_APS_LIB_DIR}/own-folder.sh" || return 1
# shellcheck source=scripts/lib/repo-resolve.sh
source "${_APS_LIB_DIR}/repo-resolve.sh"

# _REPO — the escalation-Issue guards below (unmerged paths and files in the way)
# file and comment on the `needs-boss` Bug Issue, which is a Discussion-plane
# surface, not the code plane. Resolved once here, at source time, same pattern
# as post-merge-hook.sh's _CODE_REPO/_DISCUSSION_REPO. A caller (or a test) may
# still override _REPO by assigning it after sourcing this file.
_REPO="$(_resolve_discussion_repo)"

auto_pull_step_teamlog() {
  bash "${_APS_SCRIPT_DIR}/rotate-team-log.sh" comment "$1" || true
}

# _auto_pull_bug_issue <title> <body> <recurrence-body>: one open Issue per title.
_auto_pull_bug_issue() {
  local title="$1" body="$2" again="$3" existing url
  existing=$(gh issue list --repo "${_REPO:?auto-pull-step: could not resolve the Discussion-plane repo for the needs-boss escalation Issue}" --state open \
    --json number,title \
    --jq "[.[] | select(.title == \"$title\")] | first | .number" \
    2>/dev/null || echo "")
  if [[ -n "$existing" && "$existing" != "null" ]]; then
    gh issue comment "$existing" --repo "${_REPO:?auto-pull-step: could not resolve the Discussion-plane repo for the needs-boss escalation Issue}" \
      --body "$again" 2>/dev/null || true
    echo "[post-merge-hook] auto-pull: updated Bug Issue #$existing (recurrence)"
    return 0
  fi
  url=$(gh issue create --repo "${_REPO:?auto-pull-step: could not resolve the Discussion-plane repo for the needs-boss escalation Issue}" \
    --title "$title" --label "needs-boss" --body "$body" 2>/dev/null || echo "")
  if [[ -n "$url" ]]; then
    echo "[post-merge-hook] auto-pull: opened Bug Issue $url"
  else
    echo "[post-merge-hook] auto-pull: could not create Bug Issue (non-fatal)" >&2
  fi
}

auto_pull_step() {
  local repo_root="${1:-}"
  local AUTO_PULL_SUCCESS=0
  local DEFAULT_BRANCH ELSEWHERE ELSEWHERE_MSG FETCH_OUT FETCH_RC LOCAL REMOTE
  local AUTO_PULL_BLOCKED_MARKER AUTO_PULL_BLOCKED_MODIFIED_MARKER UNMERGED_FILES UNMERGED_LIST TS
  local BEHIND_COUNT PULL_OUT PULL_RC MSG WARN_MSG AHEAD_COUNT CURRENCY_MSG
  local GIT_DIR_PATH GIT_COMMON_DIR_PATH GIT_DIR_ABS GIT_COMMON_DIR_ABS LINKED_ERR_MSG

  # D#2563 hardening: a linked worktree (git-dir != git-common-dir) refuses this
  # step outright. This hook is meant to run from the shared main checkout.
  GIT_DIR_PATH=$(git -C "$repo_root" rev-parse --git-dir 2>/dev/null || echo "")
  GIT_COMMON_DIR_PATH=$(git -C "$repo_root" rev-parse --git-common-dir 2>/dev/null || echo "")
  if [[ -n "$GIT_DIR_PATH" && -n "$GIT_COMMON_DIR_PATH" ]]; then
    # Neither is guaranteed absolute — a plain (non-worktree) repo prints
    # both as the same relative ".git", and only a linked worktree's
    # --git-common-dir is reliably absolute. Normalise both the same way,
    # relative to $repo_root, before comparing, or a plain repo's two equal
    # relative strings can end up compared against one already-absolute one.
    GIT_DIR_ABS=$(cd "$repo_root" 2>/dev/null && cd "$GIT_DIR_PATH" 2>/dev/null && pwd || echo "$GIT_DIR_PATH")
    GIT_COMMON_DIR_ABS=$(cd "$repo_root" 2>/dev/null && cd "$GIT_COMMON_DIR_PATH" 2>/dev/null && pwd || echo "$GIT_COMMON_DIR_PATH")
    if [[ "$GIT_DIR_ABS" != "$GIT_COMMON_DIR_ABS" ]]; then
      LINKED_ERR_MSG="[$(date +%H:%M)] post-merge-hook: ERROR — repo_root ($repo_root) is a linked worktree (git-dir $GIT_DIR_ABS != git-common-dir $GIT_COMMON_DIR_ABS), not the shared main checkout. Nothing was pulled. Run this hook from the main checkout instead."
      auto_pull_step_teamlog "$LINKED_ERR_MSG"
      echo "$LINKED_ERR_MSG" >&2
      return 2
    fi
  fi

  if ! ELSEWHERE=$(own_folder_on_default "$repo_root"); then
    ELSEWHERE_MSG="[$(date +%H:%M)] post-merge-hook: auto-pull left out — $ELSEWHERE"
    auto_pull_step_teamlog "$ELSEWHERE_MSG"
    echo "$ELSEWHERE_MSG" >&2
    return 1
  fi
  DEFAULT_BRANCH=$(own_folder_default_branch "$repo_root")

  # Prune stale worktree entries before pulling — prevents "already used by worktree" errors
  git -C "$repo_root" worktree prune 2>/dev/null || true

  FETCH_OUT=$(git -C "$repo_root" fetch origin "$DEFAULT_BRANCH" 2>&1) && FETCH_RC=0 || FETCH_RC=$?
  if [[ $FETCH_RC -ne 0 ]]; then
    echo "[post-merge-hook] Warning: fetch origin $DEFAULT_BRANCH returned error (non-fatal): $FETCH_OUT" >&2
  fi

  LOCAL=$(git -C "$repo_root" rev-parse HEAD 2>/dev/null || echo "")
  REMOTE=$(git -C "$repo_root" rev-parse "origin/$DEFAULT_BRANCH" 2>/dev/null || echo "")

  if [[ -n "$LOCAL" && "$LOCAL" == "$REMOTE" ]]; then
    AUTO_PULL_SUCCESS=1 # Already up to date — silent no-op
  else
    # ── Unmerged-paths guard: check BEFORE attempting pull ───────────────────
    # A pull aborts with "unmerged files" when the index has UU entries. Detect
    # pre-emptively so we can emit one loud warning instead of a cryptic fail.
    AUTO_PULL_BLOCKED_MARKER="${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}/auto-pull-blocked"
    AUTO_PULL_BLOCKED_MODIFIED_MARKER="${AUTONOMOUS_TEAM_STATE_DIR:-$HOME/.autonomous-forever-state}/auto-pull-blocked-modified"
    UNMERGED_FILES=$(git -C "$repo_root" diff --name-only --diff-filter=U 2>/dev/null || echo "")
    if [[ -n "$UNMERGED_FILES" ]]; then
      if [[ -f "$AUTO_PULL_BLOCKED_MARKER" ]]; then
        # Marker already set from a previous run — suppress duplicate noise
        echo "[post-merge-hook] auto-pull: unmerged paths detected — skipping pull (already reported, marker present)"
      else
        UNMERGED_LIST=$(echo "$UNMERGED_FILES" | head -5 | tr '\n' ' ')
        TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

        # Write marker to suppress duplicates on subsequent merges
        mkdir -p "$(dirname "$AUTO_PULL_BLOCKED_MARKER")"
        printf 'ts=%s\nfiles=%s\n' "$TS" "$UNMERGED_LIST" > "$AUTO_PULL_BLOCKED_MARKER"

        WARN_MSG="[$(date +%H:%M)] post-merge-hook: WARNING needs-boss — auto-pull blocked by unmerged paths in parent repo: ${UNMERGED_LIST}. Resolve manually, then rm $AUTO_PULL_BLOCKED_MARKER"
        auto_pull_step_teamlog "$WARN_MSG"
        echo "$WARN_MSG" >&2

        _auto_pull_bug_issue "[Bug] post-merge-hook auto-pull blocked by unmerged paths in parent repo" \
          "Detected at ${TS}. Parent repo has unmerged paths blocking auto-pull.

Unmerged files (first 5):
${UNMERGED_FILES}

**Resolution**: resolve the conflicts in the repo root, keeping what you need, then remove the marker:
\`\`\`
rm $AUTO_PULL_BLOCKED_MARKER
\`\`\`
" \
          "Recurred at ${TS}. Unmerged files: ${UNMERGED_LIST}"
        echo "[post-merge-hook] auto-pull: marker written — subsequent merges will suppress duplicate warnings"
      fi
    else
      # own_folder_fast_forward runs git with LC_ALL=C: the branch below reads
      # git's English error text (D#1911, item 9).
      PULL_OUT=$(own_folder_fast_forward "$repo_root") && PULL_RC=0 || PULL_RC=$?
      if [[ $PULL_RC -eq 0 ]]; then
        echo "[post-merge-hook] auto-pull: pulled $DEFAULT_BRANCH successfully"
        AUTO_PULL_SUCCESS=1
        # Clear stale markers if a previous blocked run left one
        if [[ -f "${AUTO_PULL_BLOCKED_MARKER:-}" ]]; then
          rm -f "$AUTO_PULL_BLOCKED_MARKER"
          echo "[post-merge-hook] auto-pull: cleared stale auto-pull-blocked marker"
        fi
        if [[ -f "${AUTO_PULL_BLOCKED_MODIFIED_MARKER:-}" ]]; then
          rm -f "$AUTO_PULL_BLOCKED_MODIFIED_MARKER"
          echo "[post-merge-hook] auto-pull: cleared stale auto-pull-blocked-modified marker"
        fi
      elif echo "$PULL_OUT" | grep -q "would be overwritten"; then
        # The person's own files are in the way, changed or untracked. They stay.
        BEHIND_COUNT=$(git -C "$repo_root" rev-list --count "HEAD..origin/$DEFAULT_BRANCH" 2>/dev/null || echo "unknown")
        if [[ -f "$AUTO_PULL_BLOCKED_MODIFIED_MARKER" ]]; then
          echo "[post-merge-hook] auto-pull: files are still in the way — skipping escalation (already reported, marker present)"
        else
          TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
          mkdir -p "$(dirname "$AUTO_PULL_BLOCKED_MODIFIED_MARKER")"
          printf 'ts=%s\n' "$TS" > "$AUTO_PULL_BLOCKED_MODIFIED_MARKER"

          WARN_MSG="[$(date +%H:%M)] post-merge-hook: WARNING needs-boss — auto-pull SKIPPED, the project folder is ${BEHIND_COUNT} commit(s) behind origin/$DEFAULT_BRANCH and files in it are in the way. Nothing was changed. Commit them or move them aside, run: git pull --ff-only, then rm $AUTO_PULL_BLOCKED_MODIFIED_MARKER
$PULL_OUT"
          auto_pull_step_teamlog "$WARN_MSG"
          echo "$WARN_MSG" >&2

          _auto_pull_bug_issue "[Bug] post-merge-hook auto-pull blocked by files in the project folder" \
            "Detected at ${TS}. The project folder is ${BEHIND_COUNT} commit(s) behind origin/$DEFAULT_BRANCH and files in it are in the way. Nothing was changed.

\`\`\`
$PULL_OUT
\`\`\`

**Resolution**: commit the named files or move them aside, run \`git pull --ff-only\`, then remove the marker:
\`\`\`
rm $AUTO_PULL_BLOCKED_MODIFIED_MARKER
\`\`\`
" \
            "Recurred at ${TS}. ${BEHIND_COUNT} commit(s) behind origin/$DEFAULT_BRANCH."
          echo "[post-merge-hook] auto-pull: marker written — subsequent merges will suppress duplicate warnings"
        fi
      else
        MSG="[$(date +%H:%M)] post-merge-hook: auto-pull FAILED, nothing was changed. If $DEFAULT_BRANCH has commits of its own, push them or rebase them yourself. $PULL_OUT"
        auto_pull_step_teamlog "$MSG"
        echo "$MSG" >&2
      fi
    fi
  fi

  # Only report success on a path that actually pulled (or was already current)
  # — never on a decline or a failure, so a retry re-attempts.
  if [[ "$AUTO_PULL_SUCCESS" == "1" ]]; then
    # Post-pull currency assertion: prove the step that just ran actually
    # worked, rather than trusting a zero exit code alone.
    AHEAD_COUNT=$(git -C "$repo_root" rev-list --count "HEAD..origin/$DEFAULT_BRANCH" 2>/dev/null || echo "")
    if [[ "$AHEAD_COUNT" != "0" ]]; then
      CURRENCY_MSG="[$(date +%H:%M)] post-merge-hook: WARNING — auto_pull reported success but parent repo is still ${AHEAD_COUNT:-unknown} commit(s) behind origin/$DEFAULT_BRANCH."
      auto_pull_step_teamlog "$CURRENCY_MSG"
      echo "$CURRENCY_MSG" >&2
    fi
    return 0
  fi
  return 1
}
