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
# Usage:
#   seed-memories.sh --repo <abs path of the final checkout> --seeds <dir of *.md>
#                    [--dry-run]
#
# Safe to run again at any time (first engine start, after an update, after the
# checkout has been moved): a run with nothing missing changes nothing.
# FX_SKIP_MEMORY_SEED=1 turns it into a no-op (throwaway mirrors, test runs).

set -euo pipefail

REPO=""
SEEDS=""
DRY_RUN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift 2 ;;
    --seeds) SEEDS="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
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

REPO_ABS="$(cd "$REPO" && pwd -P)"
SLUG="$(printf '%s' "$REPO_ABS" | sed 's/[^A-Za-z0-9]/-/g')"
DEST="$CONFIG_DIR/projects/$SLUG/memory"

# Never write inside the repo, whatever the environment says.
case "$DEST/" in
  "$REPO_ABS"/*)
    echo "seed-memories: refusing: the memory directory $DEST is inside the repo" >&2
    exit 2 ;;
esac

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
  cp "$f" "$DEST/$base"
  chmod u+w "$DEST/$base"
  name="$(frontmatter_field "$f" name)"
  desc="$(frontmatter_field "$f" description)"
  [[ -n "$name" ]] || name="${base%.md}"
  index="$DEST/MEMORY.md"
  # Append only when the index does not already point at this file.
  if [[ ! -f "$index" ]] || ! grep -qF "($base)" "$index"; then
    if [[ -s "$index" && -n "$(tail -c1 "$index")" ]]; then
      printf '\n' >> "$index"
    fi
    if [[ -n "$desc" ]]; then
      printf -- '- [%s](%s) — %s\n' "$name" "$base" "$desc" >> "$index"
    else
      printf -- '- [%s](%s)\n' "$name" "$base" >> "$index"
    fi
  fi
  added=$((added + 1))
done
shopt -u nullglob

echo "seed-memories: $DEST — $added added, $kept already present"
