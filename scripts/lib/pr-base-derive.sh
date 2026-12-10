#!/usr/bin/env bash
# pr-base-derive.sh -- the ONE place a PR's project-gate base sha is derived.
# Sourced by run-pr-tests.sh and gate1-invoke.sh.
#
# pr_base_derive PR REPO  -> prints a 40-hex sha, or nothing (fail closed:
# project mode stays off).
#
# The PR's base oid and base branch name come from ONE `gh pr view` call. Two
# calls were a race (CWE-367): an author who retargets the base between them
# got baseRefOid of their own branch paired with baseRefName "main". When the
# base branch is not the default branch (a stacked PR), the gate is read from
# the default branch tip instead, resolved by the branches endpoint (a bare
# commits/<name> is ambiguous with a same-named tag, CWE-706). A direct PR
# must also have an oid equal to that tip, else the base is dropped.
pr_base_derive() {
  local _pr="$1" _repo="$2" _pair _oid _name _default _sha=""
  _pair="$(gh pr view "$_pr" --repo "$_repo" --json baseRefOid,baseRefName \
    --jq '[.baseRefOid, .baseRefName] | @tsv' 2>/dev/null || true)"
  _oid="${_pair%%$'\t'*}"
  _name="${_pair#*$'\t'}"
  [ "$_pair" = "$_oid" ] && _name=""
  _default="$(gh repo view "$_repo" --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null || true)"
  if [ -z "$_oid" ] || [ -z "$_name" ] || [ -z "$_default" ]; then
    return 0
  fi
  _sha="$(gh api "repos/$_repo/branches/$_default" --jq '.commit.sha' 2>/dev/null || true)"
  if [ "$_name" = "$_default" ]; then
    # Defence in depth: the pair came from one call, but if its oid is not the
    # default branch tip right now (a retarget, or the branch moved), the
    # project gate is not read from it. Fail closed.
    [ "$_sha" = "$_oid" ] || _sha=""
  else
    echo "pr-base-derive: stacked PR (base branch $_name, default $_default): reading the project test gate from the default branch tip" >&2
  fi
  if [[ "$_sha" =~ ^[0-9a-f]{40}$ ]]; then printf '%s\n' "$_sha"; fi
  return 0
}
