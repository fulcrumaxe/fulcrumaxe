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
# Says why on stderr.

# pr_removed_names <owner/name> <number> prints "D:<path>" for every file the PR
# deletes, and "D:<old><tab><new>" for every rename.
pr_removed_names() {
  gh api "repos/$1/pulls/$2/files?per_page=100" --paginate \
    --jq 'def n: gsub("[\t\n]"; "?"); .[] | if .status == "removed" then "D:" + (.filename | n) elif .status == "renamed" then "D:" + (.previous_filename | n) + "\t" + (.filename | n) else empty end'
}

pr_changed_names() {
  local out line count=0
  out="$(gh api "repos/$1/pulls/$2/files?per_page=100" --paginate \
    --jq '.[] | "F:" + .filename, (if .previous_filename then "P:" + .previous_filename else empty end)')" \
    || { echo "the files of PR #$2 could not be read from GitHub" >&2; return 1; }
  [[ -n "$out" ]] || { echo "PR #$2 changes no file" >&2; return 1; }
  while IFS= read -r line; do
    case "$line" in
      F:*) count=$((count + 1)) ;;
      P:*) ;;
      *) echo "PR #$2 has a file name that cannot be read line by line" >&2; return 1 ;;
    esac
    printf '%s\n' "${line:2}"
  done <<<"$out"
  [[ "$count" -lt 3000 ]] || { echo "PR #$2 has 3000 files or more, GitHub lists no further" >&2; return 3; }
}
