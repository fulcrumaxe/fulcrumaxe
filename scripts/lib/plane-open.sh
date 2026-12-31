#!/usr/bin/env bash
# scripts/lib/plane-open.sh — `code-plane-pr.sh open`, for a project that
# mirrors (plane_mirror): scan the title, body and message, build, push, and
# open the pull request on the code repository.
#
#   code-plane-pr.sh open --branch B --title T --body-file F [--message M]
#       (--base-ref SHA | --no-base-gap) [--label L]... [--force [--expect SHA]]
#       [--stack-on PARENT-BRANCH | --rebase-onto-main]
#       [--delete P]... [--merged P]... [--allow-revert P]...
#       [--skip-guards REASON] [<repo-path>[=<local-file>]]...
#
# A bare <repo-path> is the local file of the same name. --base-ref is the sha
# of the tree the files were started from; --no-base-gap says they were started
# from the current tip. Run it again with --force for a fix: it moves the branch
# and, the pull request being open already, prints its number.
# --stack-on builds on the tip of an open pull request's branch and opens
# against it. --rebase-onto-main --force is the fix round after that parent was
# merged: the same files, rebuilt on the default branch, and the pull request's
# base set to it; --base-ref is the parent's old tip.

_PO_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/plane-build.sh
source "$_PO_LIB_DIR/plane-build.sh"

_po_err() { echo "plane-open: $1" >&2; }

# _po_first <slug> <jq-field> <gh pr list filters...> — the field of the first
# such pull request whose branch is in the repository itself; empty if none.
_po_first() {
  local slug="$1" field="$2"
  shift 2
  gh pr list --repo "$slug" "$@" --json "isCrossRepository,$field" \
    --jq "[.[] | select(.isCrossRepository == false)][0].$field // empty"
}

# What --rebase-onto-main may move: an open pull request's branch that is no
# other pull request's base, and whose own base is the default branch, merged or
# gone. "Merged" means a merged pull request whose head is the parent's old tip:
# a branch name alone may belong to an older pull request.
_po_may_rebase() {
  local remote="$1" slug="$2" branch="$3" default="$4" old_tip="$5" base below merged rc=0
  base="$(_po_first "$slug" baseRefName --head "$branch" --state open)" || { _po_err "could not ask for the pull request of '$branch' — refusing"; return 7; }
  if [[ -z "$base" ]]; then
    _po_err "--rebase-onto-main needs an open pull request for '$branch'; use a plain open"
    return 2
  fi
  # A fork's pull request counts too: moving its base changes what it shows.
  below="$(gh pr list --repo "$slug" --base "$branch" --state open --json number --jq '.[0].number // empty')" || { _po_err "could not check whether '$branch' is another pull request's base — refusing"; return 7; }
  if [[ -n "$below" ]]; then
    _po_err "'$branch' is the base of open pull request #$below — refusing to move it"
    return 2
  fi
  [[ "$base" != "$default" ]] || return 0
  _pp_net ls-remote --exit-code --heads "$remote" "refs/heads/$base" >/dev/null 2>&1 || rc=$?
  [[ "$rc" -ne 2 ]] || return 0
  if [[ "$rc" -ne 0 ]]; then
    _po_err "could not check whether '$base' still exists — refusing"
    return 7
  fi
  old_tip="$(git rev-parse -q --verify "${old_tip}^{commit}")" || { _po_err "--base-ref is not a commit here — refusing"; return 2; }
  merged="$(gh pr list --repo "$slug" --head "$base" --state merged --limit 100 --json isCrossRepository,headRefOid \
    --jq '.[] | select(.isCrossRepository == false) | .headRefOid')" || { _po_err "could not ask whether '$base' was merged — refusing"; return 7; }
  if ! grep -qx "$old_tip" <<<"$merged"; then
    _po_err "the pull request for '$branch' is still based on '$base', which exists and has no merged pull request with head ${old_tip:0:12} (--base-ref: the parent's tip as it was merged) — the parent has not merged; refusing"
    return 2
  fi
}

# _po_open <scratch dir> <arguments>
_po_open() {
  local tmp="$1"
  shift
  local branch="" title="" body_file="" message="" base_ref="" no_gap=false force=false
  local stack="" rebase=false expect="" skip_reason="" skip=false
  local -a pairs=() labels=() extra=() dels=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --branch|--title|--body-file|--message|--base-ref|--label|--stack-on|--expect|--skip-guards|--delete|--merged|--allow-revert)
        if [[ $# -lt 2 || -z "$2" ]]; then _po_err "$1 needs a value"; return 2; fi
        case "$1" in
          --branch) branch="$2" ;;
          --title) title="$2" ;;
          --body-file) body_file="$2" ;;
          --message) message="$2" ;;
          --base-ref) base_ref="$2" ;;
          --label) labels+=(--label "$2"); printf '%s\n' "$2" >>"$tmp/labels" ;;
          --stack-on) stack="$2" ;;
          --expect) expect="$2" ;;
          --skip-guards) skip=true; skip_reason="$2" ;;
          --delete) dels+=(--delete "$2") ;;
          *) extra+=("$1" "$2") ;;
        esac
        shift 2 ;;
      --no-base-gap) no_gap=true; shift ;;
      --force) force=true; shift ;;
      --rebase-onto-main) rebase=true; shift ;;
      -*) _po_err "unknown flag '$1'"; return 2 ;;
      *) if [[ "$1" == *=* ]]; then pairs+=("$1"); else pairs+=("$1=$1"); fi; shift ;;
    esac
  done
  if [[ -z "$branch" || -z "$title" || -z "$body_file" || $((${#pairs[@]} + ${#dels[@]})) -eq 0 ]]; then
    _po_err "--branch, --title, --body-file and at least one file or --delete are required"
    return 2
  fi
  [[ -f "$body_file" ]] || { _po_err "body file not found: $body_file"; return 2; }
  if [[ -n "$base_ref" && "$no_gap" == true ]] || [[ -z "$base_ref" && "$no_gap" != true ]]; then
    _po_err "give --base-ref <the sha of the tree you started from>, or --no-base-gap if that was the current tip"
    return 2
  fi
  if [[ "$rebase" == true && ( -n "$stack" || "$force" != true || "$no_gap" == true ) ]]; then
    _po_err "--rebase-onto-main goes with --force and --base-ref <the parent's old tip>, without --stack-on"
    return 2
  fi
  if [[ -n "$stack" && "$stack" == "$branch" ]]; then
    _po_err "a branch cannot be stacked on itself"
    return 2
  fi
  [[ -n "$message" ]] || message="$title"

  local mirror=0
  pp_push_mirror || mirror=$?
  [[ "$mirror" -ne 2 ]] || return 5
  if [[ "$mirror" -ne 0 ]]; then
    _po_err "open is for a project that mirrors (plane_mirror); here use build, push and gh pr create"
    return 5
  fi

  # Published besides the files. Scanned first, and the body that was scanned is
  # the body that is sent.
  printf '%s\n' "$title" >"$tmp/title"
  printf '%s\n' "$message" >"$tmp/message"
  cp "$body_file" "$tmp/body" || return 2
  local -a texts=("pr-title=$tmp/title" "commit-message=$tmp/message" "pr-body=$tmp/body")
  [[ ! -f "$tmp/labels" ]] || texts+=("pr-labels=$tmp/labels")
  if ! bash "$_PO_LIB_DIR/plane-scan.sh" text "${texts[@]}"; then
    _po_err "the title, message, body or a label failed the scan — nothing was pushed and no pull request opened"
    return 5
  fi

  local remote slug default target out sha rc=0
  remote="$(_pb_remote)" || return $?
  slug="$(_pb_slug)"
  default="$(_repo_config_field code_default_branch)"
  default="${default:-main}"
  if [[ "$rebase" == true ]]; then
    _po_may_rebase "$remote" "$slug" "$branch" "$default" "$base_ref" || return $?
  fi
  target="${stack:-$default}"
  if ! _pp_net fetch --quiet --no-tags "$remote" "+refs/heads/${default}:refs/remotes/${remote}/${default}" \
      "+refs/heads/${target}:refs/remotes/${remote}/${target}" 2>/dev/null; then
    _po_err "could not fetch $target from the code repository — refusing"
    return 7
  fi
  target="refs/remotes/${remote}/${target}"
  # "I started from the tip": stacked, compared with the default branch, so that
  # a file the parent changed counts as diverged instead of being reverted.
  if [[ -z "$base_ref" ]]; then
    base_ref="refs/remotes/${remote}/${default}"
    [[ -n "$stack" ]] || base_ref="$target"
  fi

  local code
  code="$(_repo_config_field code_repo)"
  local -a build=(--target-ref "$target" --base-ref "$base_ref" --branch "$branch" --message "$message" --code-repo "${code//[[:space:]]/}")
  local -a push=(--remote "$remote" --branch "$branch")
  if [[ -n "$stack" ]]; then build+=(--stack-on "$stack"); push+=(--stack-on "$stack"); fi
  if [[ "$skip" == true ]]; then build+=(--skip-guards "$skip_reason"); push+=(--skip-guards "$skip_reason"); fi
  [[ "$force" != true ]] || push+=(--force)
  [[ "$rebase" != true ]] || build+=(--rebasing)
  [[ -z "$expect" ]] || push+=(--expect "$expect")
  sha="$(bash "$_PO_LIB_DIR/code-plane-pr.sh" build "${build[@]}" "${dels[@]}" "${extra[@]}" "${pairs[@]}")" || rc=$?
  if [[ "$rc" -ne 0 || ! "$sha" =~ ^[0-9a-f]{40,64}$ ]]; then
    _po_err "build refused (exit $rc) — nothing was pushed and no pull request opened"
    return "$((rc == 0 ? 4 : rc))"
  fi
  bash "$_PO_LIB_DIR/code-plane-pr.sh" push "${push[@]}" --commit "$sha" >&2 || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    _po_err "push failed (exit $rc) — no pull request opened"
    return "$rc"
  fi

  out="$(_po_first "$slug" number --head "$branch" --state open)" || {
    _po_err "the branch is pushed, but the pull requests could not be listed — check by hand"
    return 7
  }
  if [[ -n "$out" ]]; then
    _po_err "pull request #$out is already open for '$branch'; branch updated"
    if [[ "$rebase" == true ]]; then
      gh pr edit "$out" --repo "$slug" --base "$default" >&2 || {
        _po_err "the branch is rebuilt on $default, but the pull request's base could not be set to it"
        return 1
      }
    fi
    printf '%s\n' "$out"
    return 0
  fi
  gh pr create --repo "$slug" --base "${stack:-$default}" --head "$branch" --title "$title" --body-file "$tmp/body" "${labels[@]}" || {
    rc=$?
    _po_err "the branch '$branch' is pushed, but the pull request was not opened; run the same command with --force to finish it"
    return "$rc"
  }
}

po_main() {
  local tmp rc=0
  export GH_PROMPT_DISABLED=1
  tmp="$(mktemp -d)" || return 2
  _po_open "$tmp" "$@" || rc=$?
  rm -rf "$tmp"
  return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -uo pipefail
  export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
  po_main "$@"
  exit $?
fi
