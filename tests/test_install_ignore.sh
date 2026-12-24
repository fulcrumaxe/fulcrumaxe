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
  printf '%s\n' .claude/settings.json CLAUDE.md .gitignore .autonomous-team/config.json >> "$WORK/list"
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
    # The engine folder is re-included whole: put run-time and private files in
    # it and ask git what it would add.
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
  grep -q "WARNING: git would leave" "$WORK/install.out" && bad "warned although nothing is hidden" || ok "no warning"

  printf '%s\n' 'CLAUDE.md' >> "$p/.gitignore"
  install "$lay" "$p"
  grep -q "CLAUDE.md (rule 'CLAUDE.md' in .gitignore" "$WORK/install.out" \
    && ok "a line of the person's below the block is named" \
    || bad "the hiding line was not named" "$(grep -A3 WARNING "$WORK/install.out")"
done

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
