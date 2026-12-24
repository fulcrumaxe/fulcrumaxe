#!/usr/bin/env bash
# scripts/lib/owner-wait-comment.sh — with human_approval_before_merge on, tell a
# pull request that only the owner's merge is left.
#
# post_owner_wait_comments <code repo> <project config file> <dry run: true|false> <pr:title>...
#
# A pull request with any blocking label gets no comment: it is not only waiting
# for a person. So does one whose labels cannot be read.

# shellcheck source=./merge-gate-labels.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/merge-gate-labels.sh"

post_owner_wait_comments() {
  local repo="$1" config="$2" dry_run="$3" entry pr labels nack held login owner body
  shift 3
  # The owner's login lives in the project's config; the interview sets it.
  # It is data: it goes into one argument of gh, and only if it looks like a login.
  login="$(python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1])).get("boss_github_username"); print(v if isinstance(v, str) else "")' \
    "$config" 2>/dev/null || true)"
  owner="the project owner"
  [[ "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] && owner="@$login"
  body="All reviews passed. Waiting for $owner to merge."
  for entry in "$@"; do
    pr="${entry%%:*}"
    [ -n "$pr" ] || continue
    if ! labels="$(gh pr view "$pr" --repo "$repo" --json labels --jq '.labels[].name' 2>/dev/null)"; then
      echo "PR #$pr: its labels cannot be read; no wait comment"
      continue
    fi
    held=""
    for nack in "${MERGE_GATE_NACK_LABELS[@]}"; do
      grep -qxF -- "$nack" <<<"$labels" && { held="$nack"; break; }
    done
    if [ -n "$held" ]; then
      echo "PR #$pr: labelled $held; no wait comment"
    elif [ "$dry_run" = "true" ]; then
      echo "[DRY-RUN] gh pr comment $pr --repo $repo: $body"
    else
      gh pr comment "$pr" --repo "$repo" --body "$body"
    fi
  done
}
