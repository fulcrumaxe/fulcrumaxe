#!/usr/bin/env bash
# scripts/seed-memories.sh — put the engine's seeded lessons into the user's own
# Claude Code project memory for a repo, never into the repo.
#
# Claude Code keeps a project's memory at
#   <config dir>/projects/<slug of the project's absolute path>/memory/
# where <config dir> is $CLAUDE_CONFIG_DIR or $HOME/.claude, and the slug is the
# absolute path with every character that is not a letter or digit replaced by "-"
# (so /home/me/my.repo becomes -home-me-my-repo).
#
# This script MERGES. It only adds a seed file that is missing; a file that is
# already there is the engine's own learned copy and is never overwritten, and
# nothing is ever deleted. For each file it adds, it appends one line to
# MEMORY.md (creating the index if there is none). Existing index lines are
# never rewritten.
#
# It refuses (exit 3) to write when the config dir, projects, the slug directory,
# memory or MEMORY.md is a symlink, and (exit 2) when the destination resolves
# inside the repo. New files and the index are written to a temp file in the
# same directory and moved into place. Outcomes, one line each: seeded,
# skipped (nothing missing), refused (symlink), refused (inside the repo),
# failed (exit 1).
#
# Trust boundary: the seeds are read from the engine's installed templates
# (templates/memory-seed), which the install manifest tracks; a change to them
# is reviewed like any other engine change. This script does not vouch for them.
#
# Usage:
#   seed-memories.sh --repo <abs path of the final checkout> --seeds <dir of *.md>
#                    [--dry-run]
#
# Safe to run again at any time (first engine start, after an update, after the
# checkout has been moved): a run with nothing missing changes nothing.
# FX_SKIP_MEMORY_SEED=1 turns it into a no-op (throwaway mirrors, test runs).

set -Eeuo pipefail

REPO=""
SEEDS=""
DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --seeds) SEEDS="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '2,34p' "$0"; exit 0 ;;
    *) echo "seed-memories: unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ "${FX_SKIP_MEMORY_SEED:-}" == "1" ]]; then
  echo "seed-memories: FX_SKIP_MEMORY_SEED=1 — skipping"
  exit 0
fi
if [[ -z "$REPO" || -z "$SEEDS" ]]; then
  echo "seed-memories: --repo and --seeds are required" >&2
  exit 2
fi
if [[ ! -d "$REPO" ]]; then
  echo "seed-memories: repo path does not exist: $REPO" >&2
  exit 2
fi
if [[ ! -d "$SEEDS" ]]; then
  echo "seed-memories: no seed directory at $SEEDS — nothing to seed"
  exit 0
fi

CONFIG_DIR="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"
if [[ -z "${CLAUDE_CONFIG_DIR:-}" && -z "${HOME:-}" ]]; then
  echo "seed-memories: neither CLAUDE_CONFIG_DIR nor HOME is set" >&2
  exit 2
fi
# Absolute, without a trailing slash, so the checks below test the path itself.
case "$CONFIG_DIR" in /*) ;; *) CONFIG_DIR="$PWD/$CONFIG_DIR" ;; esac
while [[ "$CONFIG_DIR" != "/" && "$CONFIG_DIR" == */ ]]; do CONFIG_DIR="${CONFIG_DIR%/}"; done

REPO_ABS="$(cd "$REPO" && pwd -P)"
# Every character that is not a letter or digit, a newline included, becomes "-".
SLUG="$(printf '%s' "${REPO_ABS//$'\n'/-}" | sed 's/[^A-Za-z0-9]/-/g')"
DEST="$CONFIG_DIR/projects/$SLUG/memory"

TMPS=()
cleanup() { [[ ${#TMPS[@]} -eq 0 ]] || rm -f "${TMPS[@]}"; }
trap cleanup EXIT
trap 'echo "seed-memories: failed: a command failed at line $LINENO" >&2' ERR
fail() { echo "seed-memories: failed: $*" >&2; exit 1; }

# canon <path> — physical path of <path>, resolving the deepest part that
# exists and appending the rest, so a not-yet-created directory is still judged
# by where it would really land. Creates nothing.
canon() {
  local p="$1" rest=""
  while [[ ! -d "$p" ]]; do
    rest="/$(basename "$p")$rest"
    p="$(dirname "$p")"
  done
  printf '%s%s' "$(cd "$p" && pwd -P)" "$rest"
}
inside_repo() { [[ "$1" == "$REPO_ABS" || "$1" == "$REPO_ABS"/* ]]; }

# Never write inside the repo, whatever the environment says (symlinks and
# relative paths resolved first; path-component match, not a string prefix).
CONFIG_REAL="$(canon "$CONFIG_DIR")"
if inside_repo "$CONFIG_REAL" || inside_repo "$(canon "$DEST")"; then
  echo "seed-memories: refused (inside the repo): the memory directory $DEST would be inside $REPO_ABS" >&2
  exit 2
fi
# Never write through a symlink: not the config dir, projects, the slug dir,
# memory, or its index.
for p in "$CONFIG_DIR" "$CONFIG_DIR/projects" "$CONFIG_DIR/projects/$SLUG" "$DEST" "$DEST/MEMORY.md"; do
  if [[ -L "$p" ]]; then
    echo "seed-memories: refused (symlink): $p is a symlink; nothing was written" >&2
    exit 3
  fi
done

# frontmatter_field <file> <key> — value of a top-level key in the leading
# --- block, with one pair of surrounding quotes removed.
frontmatter_field() {
  awk -v key="$2" '
    NR == 1 { if ($0 != "---") exit; next }
    $0 == "---" { exit }
    index($0, key ":") == 1 {
      v = substr($0, length(key) + 2)
      sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v)
      if (v ~ /^".*"$/ || v ~ /^'"'"'.*'"'"'$/) v = substr(v, 2, length(v) - 2)
      print v; exit
    }' "$1"
}

added=0
kept=0
shopt -s nullglob
for f in "$SEEDS"/*.md; do
  base="$(basename "$f")"
  [[ "$base" == "MEMORY.md" ]] && continue
  [[ -L "$f" ]] && continue
  if [[ -e "$DEST/$base" || -L "$DEST/$base" ]]; then
    kept=$((kept + 1))
    continue
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would seed $base -> $DEST/"
    added=$((added + 1))
    continue
  fi
  mkdir -p "$DEST"
  # Re-check after creating: a component swapped for a symlink meanwhile.
  if [[ -L "$DEST" || -L "$CONFIG_DIR/projects" || -L "$CONFIG_DIR/projects/$SLUG" ]]; then
    echo "seed-memories: refused (symlink): $DEST changed under us; nothing more was written" >&2
    exit 3
  fi
  tmp="$(mktemp "$DEST/.seed.XXXXXX")"; TMPS+=("$tmp")
  cp "$f" "$tmp"
  chmod 644 "$tmp"
  # ln refuses an existing name (a dangling symlink included), so a file that
  # appeared since the check above is never replaced.
  if ln "$tmp" "$DEST/$base" 2>/dev/null; then
    rm -f "$tmp"
  elif [[ -e "$DEST/$base" || -L "$DEST/$base" ]]; then
    rm -f "$tmp"
    kept=$((kept + 1))
    continue
  else
    fail "could not place $DEST/$base"
  fi
  name="$(frontmatter_field "$f" name)"
  desc="$(frontmatter_field "$f" description)"
  [[ -n "$name" ]] || name="${base%.md}"
  index="$DEST/MEMORY.md"
  if [[ -L "$index" ]]; then
    echo "seed-memories: refused (symlink): $index is a symlink" >&2
    exit 3
  fi
  # Append only when the index does not already point at this file. The new
  # index is built beside the old one and renamed over it.
  if [[ ! -f "$index" ]] || ! grep -qF "($base)" "$index"; then
    itmp="$(mktemp "$DEST/.index.XXXXXX")"; TMPS+=("$itmp")
    if [[ -f "$index" ]]; then
      cat "$index" > "$itmp"
      if [[ -s "$index" && -n "$(tail -c1 "$index")" ]]; then
        printf '\n' >> "$itmp"
      fi
    fi
    if [[ -n "$desc" ]]; then
      printf -- '- [%s](%s) — %s\n' "$name" "$base" "$desc" >> "$itmp"
    else
      printf -- '- [%s](%s)\n' "$name" "$base" >> "$itmp"
    fi
    chmod 644 "$itmp"
    mv -f "$itmp" "$index"
  fi
  added=$((added + 1))
done
shopt -u nullglob

if [[ "$added" -gt 0 ]]; then
  echo "seed-memories: seeded $added file(s) into $DEST ($kept already present)"
else
  echo "seed-memories: skipped, nothing missing in $DEST ($kept already present)"
fi
