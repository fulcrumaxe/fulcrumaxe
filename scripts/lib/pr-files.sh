#!/usr/bin/env bash
# scripts/lib/pr-files.sh — what a pull request changes. Sourced, defines
# functions only.
#
# pr_changed_names <owner/name> <number> prints every changed path, the old name
# of a rename too (`gh pr diff` leaves those out, is refused above 300 files and
# `gh pr view --json files` stops at 100).
#   0  the whole list
#   1  not read, or nothing listed
#   3  GitHub's limit of 3000 files is reached, so the list may be incomplete

pr_changed_names() {
  local out line count=0
  out="$(gh api "repos/$1/pulls/$2/files?per_page=100" --paginate \
    --jq '.[] | "F:" + .filename, (if .previous_filename then "P:" + .previous_filename else empty end)')" || return 1
  while IFS= read -r line; do
    case "$line" in
      F:*) count=$((count + 1)) ;;
      P:*) ;;
      *) return 1 ;; # empty, or a path that cannot be read line by line
    esac
    printf '%s\n' "${line:2}"
  done <<<"$out"
  [[ "$count" -gt 0 ]] || return 1
  [[ "$count" -lt 3000 ]] || return 3
}
