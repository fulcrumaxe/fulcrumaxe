#!/usr/bin/env bash
# scripts/lib/planned-prs-gate.sh — hard-blocks an executor spawn against a
# Discussion whose Spec carries no anchored `planned_prs:` declaration
# (D#2272).
#
# .claude/agents/project-manager.md already said the field is "required" and
# then, two lines later, licensed a Spec written without it to still ship —
# a rule that licenses its own omission is not a rule. 11 of the 16
# Discussions filed 2026-09-02 shipped without the field, which is the
# measurement of that self-cancelling wording. This file moves the
# requirement off the role card and onto the executor spawn path itself, at
# the same enforcement point scripts/lib/spec-ready-gate.sh (D#1798) already
# occupies.
#
# scripts/spawn-agent.sh is on the PreToolUse forbidden-command list and
# cannot be executed to test it directly — same reasoning as
# spec-ready-gate.sh and resolve-spec-text.sh — so this file defines a
# sourceable function a shell test can call directly instead of paraphrasing
# the gate's logic.
#
# Resolution is NOT reimplemented here: discussion_close_decision (the merge
# guard) and planned_prs_gate_check (this spawn gate) both call the one
# shared resolve_planned_prs() in discussion-close-guard.sh. Two copies of
# "where does the number live" is the exact drift that caused D#1566.
#
# Usage (source, then call):
#   source "$REPO_ROOT/scripts/lib/planned-prs-gate.sh"
#   if ! planned_prs_gate_check "$DISCUSSION"; then
#     exit 1
#   fi
#
# Override: SPAWN_AGENT_ALLOW_NO_PLANNED_PRS=1 plus a required
# SPAWN_AGENT_ALLOW_NO_PLANNED_PRS_REASON (same idiom as
# SPAWN_AGENT_ALLOW_NO_SPEC) — refused unless both are set.

_PLANNED_PRS_GATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_PLANNED_PRS_GATE_REPO_ROOT="${REPO_ROOT:-$(cd "$_PLANNED_PRS_GATE_DIR/../.." && pwd)}"

# shellcheck source=scripts/lib/discussion-close-guard.sh
source "$_PLANNED_PRS_GATE_DIR/discussion-close-guard.sh"
# shellcheck source=scripts/lib/repo-resolve.sh
source "$_PLANNED_PRS_GATE_DIR/repo-resolve.sh"

# _panel_gate <discussion_number> <discussion json>
#   The order of work: a [Critical] or [Feature] Spec comes after a consensus
#   panel. Returns 1 when such a Discussion has no specialist's comment, unless
#   SPAWN_AGENT_SKIP_PANEL_REASON says why the panel is skipped.
_panel_gate() {
  local disc_num="$1" verdict
  verdict=$(printf '%s' "$2" | python3 -c '
import json, re, sys
d = json.load(sys.stdin)
if not re.search(r"\[(Critical|Feature)\]", d.get("title") or ""):
    sys.exit(0)
roles = r"(?:fx-)?(?:technical-architect|security-expert|cost-analyst|product-owner|performance-expert)"
nodes = (d.get("comments") or {}).get("nodes") or []
if not any(re.search(r"\"agent\"\s*:\s*\"" + roles + r"\"", n.get("body") or "") for n in nodes):
    print("no-panel")
' 2>/dev/null) || verdict=""
  [[ "$verdict" == "no-panel" ]] || return 0
  if [[ -n "${SPAWN_AGENT_SKIP_PANEL_REASON:-}" ]]; then
    echo "NOTE: skipping the consensus panel for Discussion #$disc_num — reason: $SPAWN_AGENT_SKIP_PANEL_REASON" >&2
    return 0
  fi
  echo "Spawn blocked: Discussion #$disc_num is [Critical] or [Feature] and no specialist of the consensus panel has commented." >&2
  echo "  Order of work: start the panel's specialists, post their comments (each with its AGENT_OUTPUT block), then project-manager writes the Spec." >&2
  echo "  Or skip the panel on purpose: SPAWN_AGENT_SKIP_PANEL_REASON=\"why\"." >&2
  echo "  For a Spec written before this rule, run the panel with: bash ${BASH_SOURCE[0]%/lib/*}/spawn-agent.sh --role technical-architect --discussion $disc_num --task-prompt \"Review the Spec of Discussion #$disc_num and post your comment\" (or put SPAWN_AGENT_SKIP_PANEL_REASON=\"Spec written before the panel rule\" in front of the refused command)." >&2
  return 1
}

# panel_gate_check <discussion_number>
#   The same rule for project-manager, which would write the Spec. A Discussion
#   that cannot be read lets it start: it builds nothing, and the executor's
#   gate reads it again and refuses then.
panel_gate_check() {
  local disc_num="${1:-}" repo disc_data
  [[ "$disc_num" =~ ^[0-9]+$ ]] || return 0
  repo="$(_resolve_repo 2>/dev/null)" || return 0
  [[ -n "$repo" ]] || return 0
  disc_data=$(gh api graphql \
    -f query="query { repository(owner:\"${repo%%/*}\", name:\"${repo##*/}\") { discussion(number:$disc_num) { title body comments(first:100) { nodes { body } } } } }" \
    --jq '.data.repository.discussion' 2>/dev/null) || return 0
  [[ -n "$disc_data" ]] || return 0
  _panel_gate "$disc_num" "$disc_data"
}

# planned_prs_gate_check <discussion_number>
#   Returns 0 (prints nothing on the happy path) when the Spec — body or any
#   comment — carries an anchored `planned_prs: N` declaration.
#   Returns 1 and prints the reason plus a fix and the override to stderr
#   otherwise.
#   Fails closed: a failed GraphQL fetch blocks the spawn rather than
#   silently passing — matches how the SPEC_READY gate treats an unreadable
#   body at this same call site.
planned_prs_gate_check() {
  local disc_num="${1:-}"
  if [[ -z "$disc_num" ]]; then
    echo "planned_prs_gate_check: usage: planned_prs_gate_check <discussion_number>" >&2
    return 1
  fi
  # Defense in depth: $disc_num is interpolated directly into the GraphQL
  # query text below. No untrusted caller exists today, but a numeric guard
  # costs one line and closes the class rather than trusting every future
  # caller to keep validating upstream (same guard resolve_spec_text.sh uses).
  if [[ ! "$disc_num" =~ ^[0-9]+$ ]]; then
    echo "planned_prs_gate_check: discussion number must be numeric, got: $disc_num" >&2
    return 1
  fi

  local repo owner name
  repo="$(_resolve_repo)"
  if [[ -z "$repo" ]]; then
    echo "planned_prs_gate_check: could not resolve target repo — blocking Discussion #$disc_num spawn." >&2
    return 1
  fi
  owner="${repo%%/*}"
  name="${repo##*/}"

  # Body + EVERY comment page, through the same reader the post-merge hook
  # uses (scripts/lib/read_discussion.py). PMs post Specs - and therefore
  # planned_prs - as comments (D#2064), and a Discussion past 100 comments
  # used to be read from its first page only, so a declaration on a later
  # page was reported as missing. The pages are merged inside the reader and
  # reach this shell on stdout, never through argv or the environment.
  local disc_data
  disc_data=$(python3 "$_PLANNED_PRS_GATE_DIR/read_discussion.py" "$disc_num" --repo "$repo" 2>/dev/null) || disc_data=""

  # `fetched` is the reader's word that at least one page arrived. The node id
  # plays no part in this decision, so a reply without one does not refuse.
  if ! printf '%s' "$disc_data" | python3 -c "import json,sys; sys.exit(0 if json.load(sys.stdin).get('fetched') is True else 1)" 2>/dev/null; then
    echo "planned_prs_gate_check: could not fetch Discussion #$disc_num (GraphQL read failed) — blocking spawn rather than trusting an unread Spec. Retry, or check GitHub API connectivity." >&2
    return 1
  fi

  local body comments_text complete
  body=$(printf '%s' "$disc_data" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('body','') or '')" 2>/dev/null || echo "")
  comments_text=$(printf '%s' "$disc_data" | python3 -c "
import json, sys
d = json.load(sys.stdin)
nodes = (d.get('comments') or {}).get('nodes') or []
print('\n'.join(n.get('body', '') for n in nodes))
" 2>/dev/null || echo "")
  # Anything but a literal complete:true is an incomplete read.
  complete=$(printf '%s' "$disc_data" | python3 -c "import json,sys; d=json.load(sys.stdin); print('true' if d.get('complete') is True else 'false')" 2>/dev/null || echo "false")

  _panel_gate "$disc_num" "$disc_data" || return 1

  resolve_planned_prs "$body" "$comments_text"

  if [[ -n "$PLANNED_PRS" ]]; then
    if [[ "$complete" != "true" ]]; then
      echo "planned_prs_gate_check: Warning: the comment read of Discussion #$disc_num was incomplete (a page failed to load) — a later comment may govern planned_prs (non-fatal, a declaration was found)" >&2
    fi
    return 0
  fi

  if [[ "${SPAWN_AGENT_ALLOW_NO_PLANNED_PRS:-0}" == "1" ]]; then
    local reason="${SPAWN_AGENT_ALLOW_NO_PLANNED_PRS_REASON:-}"
    if [[ -z "$reason" ]]; then
      echo "planned_prs_gate_check: SPAWN_AGENT_ALLOW_NO_PLANNED_PRS=1 set without SPAWN_AGENT_ALLOW_NO_PLANNED_PRS_REASON — override refused. State a reason." >&2
      return 1
    fi
    echo "WARN: SPAWN_AGENT_ALLOW_NO_PLANNED_PRS override for Discussion #$disc_num — reason: $reason" >&2
    return 0
  fi

  if [[ "$complete" != "true" ]]; then
    echo "Spawn blocked: the comment read of Discussion #$disc_num was incomplete (a page failed to load) and no 'planned_prs:' declaration was found in the part that was read - it may sit in the part that was not. Retry, or check GitHub API connectivity." >&2
    echo "  Override (only if you know the declaration exists): SPAWN_AGENT_ALLOW_NO_PLANNED_PRS=1 plus SPAWN_AGENT_ALLOW_NO_PLANNED_PRS_REASON=\"...\"." >&2
    return 1
  fi

  echo "Spawn blocked: Discussion #$disc_num's Spec (body or comments) carries no anchored 'planned_prs:' declaration." >&2
  echo "  Fix: the Spec frontmatter must declare planned_prs: N (the number of PRs this plan needs), or planned_prs: 0 with a one-line reason when completion is operational rather than a PR." >&2
  echo "  Override: SPAWN_AGENT_ALLOW_NO_PLANNED_PRS=1 plus SPAWN_AGENT_ALLOW_NO_PLANNED_PRS_REASON=\"...\" (document why in the spawn context)." >&2
  return 1
}
