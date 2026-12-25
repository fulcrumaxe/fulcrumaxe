#!/usr/bin/env bash
# tests/test_install_ignore.sh -- after an install, git ignore rules that were
# already there (common in code repositories) hide no installed file, and the
# private files stay ignored. Both layouts. No network: gh is a stub that fails.
set -uo pipefail
export FX_SKIP_MEMORY_SEED=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="$REPO_ROOT/loop-bootstrap/bootstrap.sh"
WORK="$(mktemp -d)"; WORK="$(readlink -f "$WORK")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" BOOTSTRAP_SKIP_TEAMLOG=1
unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; [ -z "${2:-}" ] || printf '%s\n' "$2" | head -8 | sed 's/^/        /'; }
empty() { if [ -z "$2" ]; then ok "$1"; else bad "$1" "$2"; fi; }

install() { bash "$BOOTSTRAP" --repo acme/plans --layout "$1" "$2" >"$WORK/install.out" 2>&1; }

for lay in 2 1; do
  echo "layout $lay"
  p="$WORK/p$lay"
  git init -q "$p"
  printf '%s\n' lib/ build/ dist/ bin/ '*.log' '.claude/*' .claude docs/ '*.json' '*.md' '.*' > "$p/.gitignore"
  if install "$lay" "$p"; then ok "install"; else bad "install" "$(tail -8 "$WORK/install.out")"; continue; fi

  python3 -c 'import json,sys
print("\n".join(r["path"] for r in json.load(open(sys.argv[1]))["files"]))' "$p/.autonomous-team/engine-files.json" > "$WORK/list"
  # .gitignore was there, and the `.*` rule above ignored it: it stays that way.
  printf '%s\n' .claude/settings.json CLAUDE.md .autonomous-team/config.json >> "$WORK/list"
  n="$(wc -l < "$WORK/list")"
  [ "$n" -gt 100 ] && ok "$n installed files listed" || bad "the list is too short ($n)"
  empty "no installed file is ignored" "$(git -C "$p" check-ignore --no-index --stdin < "$WORK/list")"
  git -C "$p" add -A
  git -C "$p" ls-files > "$WORK/staged"
  empty "git add -A stages every one of them" "$(grep -vxF -f "$WORK/staged" "$WORK/list")"

  private=(.claude/settings.local.json .claude/worktrees/a/f .claude/projects/x .env .env.local
    .autonomous-team/dashboard-token .autonomous-team/scheduled-jobs/job.log .autonomous-team/loop-runs/1.json
    .autonomous-team/notification-log.jsonl .autonomous-team/route-decisions.jsonl
    .autonomous-team/sessions/s.json .autonomous-team/traces/t.json .autonomous-team/audit.jsonl
    .autonomous-team/state.db node_modules/x/y.js)
  engine=""; [ "$lay" = 2 ] && engine=".fulcrumaxe/engine/"
  private+=("${engine}scripts/__pycache__/x.pyc" "${engine}fx_engine/x.pyc" "${engine}.env")
  [ "$lay" = 2 ] && private+=("${engine}scripts/run.log")
  [ "$(wc -l < "$p/.gitignore")" -lt 2000 ] && ok ".gitignore stays readable" || bad "too long"
  open=""
  for f in "${private[@]}"; do git -C "$p" check-ignore -q --no-index "$f" || open+="$f "; done
  empty "every private path stays ignored" "$open"

  if [ "$lay" = 2 ]; then
    # Put run-time and private files in the engine folder and ask git what it
    # would add.
    git -C "$p" -c user.name=t -c user.email=t@t commit -qm install
    for f in .autonomous-team/state.json .autonomous-team/sessions/s.json .autonomous-team/traces/t.json \
             .claude/settings.local.json scripts/run.log scripts/server.pem scripts/deploy.key scripts/api.token \
             dashboard-token state.db state.db-wal stats.duckdb audit.jsonl blackboard/b.json .env .env.local \
             scripts/__pycache__/x.pyc node_modules/x/y.js; do
      mkdir -p "$(dirname "$p/.fulcrumaxe/engine/$f")" && echo x > "$p/.fulcrumaxe/engine/$f"
    done
    empty "git add -A would add none of the private files in the engine folder" \
      "$(git -C "$p" add -A --dry-run | grep '\.fulcrumaxe/')"
  fi

  before="$(cat "$p/.gitignore")"
  install "$lay" "$p"
  [ "$before" = "$(cat "$p/.gitignore")" ] && ok "a second install changes nothing in .gitignore" \
    || bad "a second install rewrote .gitignore" "$(diff <(printf '%s\n' "$before") "$p/.gitignore")"
  grep -A20 "WARNING: git would leave" "$WORK/install.out" | grep '(rule' | grep -v '^  \.gitignore ' \
    && bad "something but .gitignore is named as hidden" || ok "nothing but the ignored .gitignore is named"

  printf '%s\n' 'CLAUDE.md' >> "$p/.gitignore"
  install "$lay" "$p"
  grep -q "CLAUDE.md (rule 'CLAUDE.md' in .gitignore" "$WORK/install.out" \
    && ok "a line of the person's below the block is named" \
    || bad "the hiding line was not named" "$(grep -A3 WARNING "$WORK/install.out")"
done

# What `git add -A` would stage before and after an install: the difference is
# files the installer created, and nothing of the person's.
would_stage() { git -C "$1" add -A --dry-run | sed "s/^add '//; s/'\$//" | LC_ALL=C sort; }
theirs=(.mcp.json CLAUDE.md .claude/settings.json requirements.txt .claude/private.md
  .claude/agents/mine.key scripts/private.sh hooks/token.txt .autonomous-team/notes.txt
  .fulcrumaxe/secret.txt)

check_nothing_of_theirs() { # <layout> <name> <setup command, run inside the project>
  local lay="$1" name="$2" p="$WORK/s$lay-$2" f new run
  git init -q "$p"
  for f in "${theirs[@]}"; do
    mkdir -p "$(dirname "$p/$f")"
    case "$f" in *.json) echo '{}' > "$p/$f" ;; *) echo mine > "$p/$f" ;; esac
  done
  (cd "$p" && eval "$3")
  # What was already open to git add -A is the person's business, not ours.
  would_stage "$p" > "$WORK/before"
  (cd "$p" && find . -path ./.git -prune -o -type f -print | sed 's|^\./||' | LC_ALL=C sort) > "$WORK/existed"
  for run in first second; do
    if ! install "$lay" "$p"; then bad "$name, layout $lay: $run install" "$(tail -8 "$WORK/install.out")"; return; fi
    would_stage "$p" > "$WORK/after"
    new="$(LC_ALL=C comm -13 "$WORK/before" "$WORK/after")"
    empty "$name, layout $lay, $run run: nothing that was there became visible" \
      "$(printf '%s\n' "$new" | LC_ALL=C comm -12 - "$WORK/existed")"
  done
  if [ "$name" = nested ]; then
    # A .gitignore inside a folder outranks the root one: not overridden, named.
    grep -q '(rule .\*. in [^ ]*/\.gitignore line 1)' "$WORK/install.out" \
      && ok "$name, layout $lay: what a nested .gitignore hides is named" \
      || bad "$name, layout $lay: hidden files were not named" "$(grep -A4 WARNING "$WORK/install.out")"
  else
    [ "$(printf '%s\n' "$new" | grep -c .)" -gt 100 ] && ok "$name, layout $lay: the installed files are visible" \
      || bad "$name, layout $lay: installed files stay hidden" "$new"
  fi
}

for lay in 2 1; do
  echo "layout $lay, the person's own ignored files"
  check_nothing_of_theirs "$lay" nested "printf '%s\n' .mcp.json CLAUDE.md requirements.txt > .gitignore; for d in .claude scripts hooks .autonomous-team .fulcrumaxe; do echo '*' > \$d/.gitignore; done"
  # In layout 1 these folders hold hundreds of engine files: see the stop above.
  [ "$lay" = 2 ] || continue
  check_nothing_of_theirs "$lay" folders-slash "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ scripts/ hooks/ .autonomous-team/ .fulcrumaxe/ > .gitignore"
  check_nothing_of_theirs "$lay" folders-bare "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude scripts hooks .autonomous-team .fulcrumaxe > .gitignore"
  check_nothing_of_theirs "$lay" folders-star "printf '%s\n' .mcp.json CLAUDE.md requirements.txt '.claude/*' 'scripts/*' 'hooks/*' '.autonomous-team/*' '.fulcrumaxe/*' > .gitignore"
  check_nothing_of_theirs "$lay" few-folders "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ > .gitignore"
  check_nothing_of_theirs "$lay" info-exclude "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ scripts/ hooks/ .autonomous-team/ .fulcrumaxe/ > .git/info/exclude"
  check_nothing_of_theirs "$lay" excludes-file "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ scripts/ hooks/ .autonomous-team/ .fulcrumaxe/ > '$WORK/global-ignore'; git config core.excludesFile '$WORK/global-ignore'"
done

# An ordinary Node .gitignore hides none of the engine: the block stays short.
keep_section() { sed -n '/^# >>> engine files that stay stageable/,/^# <<< engine files that stay stageable/p' "$1/.gitignore"; }
p="$WORK/node"; git init -q "$p"
printf '%s\n' node_modules/ dist/ build/ coverage/ .next/ out/ '*.log' '*.tsbuildinfo' .env '.env*.local' .DS_Store .vercel > "$p/.gitignore"
if install 2 "$p"; then
  n="$(keep_section "$p" | wc -l)"
  [ "$n" -le 6 ] && ok "a Node project gets $n generated lines" || bad "a Node project got $n generated lines" "$(keep_section "$p")"
else bad "install" "$(tail -8 "$WORK/install.out")"; fi

# A whole folder of theirs that would take hundreds of lines: say so and stop.
p="$WORK/stop"; git init -q "$p"; printf '%s\n' scripts/ > "$p/.gitignore"
if install 1 "$p"; then bad "installed although scripts/ hides the engine"
else
  grep -q "your rule 'scripts/' (.gitignore line 1) hides [0-9]* files" "$WORK/install.out" \
    && ok "the rule that hides too much is named" || bad "no clear sentence" "$(tail -8 "$WORK/install.out")"
  [ "$(cd "$p" && find . -path ./.git -prune -o -type f -print)" = ./.gitignore ] \
    && ok "and nothing was written" || bad "something was written"
fi

# Not ignored before: stays visible.
p="$WORK/open"; git init -q "$p"; echo '{}' > "$p/.mcp.json"
if install 2 "$p"; then
  would_stage "$p" | grep -qx .mcp.json && ok "a file that was not ignored stays stageable" || bad ".mcp.json got hidden"
else bad "install" "$(tail -8 "$WORK/install.out")"; fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
