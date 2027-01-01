#!/usr/bin/env bash
# tests/test_install_ignore.sh -- ignore rules of the project, or of a code copy
# that arrives after the install, do not keep the engine out of a commit made
# with scripts/lib/add_installed.py, and nothing of the person's that was
# ignored becomes staged. Both layouts. No network: gh is a stub that fails.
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
commit() { git -C "$1" -c user.name=t -c user.email=t@t commit -qm "$2"; }
# What the installer put there, by its own record.
recorded() { python3 -c 'import json,sys
d=json.load(open(sys.argv[1]+"/.autonomous-team/engine-files.json"))
print("\n".join(sorted({r["path"] for r in d["files"] + d["created"]})))' "$1"; }

# The person's own files, all ignored by the rules of each case.
theirs=(.mcp.json CLAUDE.md requirements.txt .claude/settings.json .claude/private.md
  .claude/agents/mine.key scripts/private.sh hooks/token.txt .autonomous-team/notes.txt)

check() { # <layout> <name> <setup command, run inside the project>
  local lay="$1" name="$2 layout $1" p="$WORK/s$lay-$2" f eng="" add
  [ "$lay" = 2 ] && eng=".fulcrumaxe/engine/"
  git init -q "$p"
  for f in "${theirs[@]}"; do
    mkdir -p "$(dirname "$p/$f")"
    case "$f" in *.json) echo '{}' > "$p/$f" ;; *) echo mine > "$p/$f" ;; esac
  done
  (cd "$p" && eval "$3")
  if ! install "$lay" "$p"; then bad "$name: install" "$(tail -8 "$WORK/install.out")"; return; fi
  grep -q '!/' <(sed -n '/BOOTSTRAP_GITIGNORE_START/,/engine-sync backup/p' "$p/.gitignore" | grep -v 'env.example\|discussion-outbox') \
    && bad "$name: the installer wrote exceptions into .gitignore" || ok "$name: no exceptions in .gitignore"
  # The code copy brings the code repository's rules on top, after the install.
  { printf '%s\n' '# code rules' lib/ build/ docs/ '.claude/*' '*.json' '*.md' scripts/ hooks/; cat "$p/.gitignore" 2>/dev/null; } > "$p/gi.new"
  mv "$p/gi.new" "$p/.gitignore"
  add="$p/${eng}scripts/lib/add_installed.py"
  if ! (cd "$p" && python3 "$add") > "$WORK/add.out" 2>&1; then bad "$name: add_installed" "$(cat "$WORK/add.out")"; return; fi
  git -C "$p" add -A 2>/dev/null
  commit "$p" install
  rm -rf "$WORK/clone"; git clone -q "$p" "$WORK/clone"
  git -C "$WORK/clone" ls-files > "$WORK/committed"
  recorded "$p" > "$WORK/all"
  [ "$(wc -l < "$WORK/all")" -gt 100 ] || bad "$name: the record is too short"
  # What was there before and ignored stays out; all else of the engine is in.
  printf '%s\n' "${theirs[@]}" > "$WORK/theirs"
  empty "$name: a fresh clone has the whole engine" \
    "$(grep -vxF -f "$WORK/theirs" "$WORK/all" | grep -vxF -f "$WORK/committed")"
  empty "$name: nothing ignored of the person's was committed" "$(grep -xF -f "$WORK/theirs" "$WORK/committed")"
}

for lay in 2 1; do
  echo "layout $lay"
  check "$lay" folders "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ scripts/ hooks/ .autonomous-team/notes.txt > .gitignore"
  check "$lay" nested "printf '%s\n' .mcp.json CLAUDE.md requirements.txt > .gitignore; for d in .claude scripts hooks .autonomous-team; do echo '*' > \$d/.gitignore; done"
  check "$lay" info-exclude "printf '%s\n' .mcp.json CLAUDE.md requirements.txt .claude/ scripts/ hooks/ .autonomous-team/notes.txt > .git/info/exclude"
done

echo "a person's own ignored file is named apart"
p="$WORK/y"; git init -q "$p"; mkdir -p "$p/.claude"; echo '{}' > "$p/.claude/settings.json"
printf '%s\n' .claude/ > "$p/.gitignore"
if install 2 "$p"; then
  apart="$(sed -n '/stay out of git on purpose:/,$p' "$WORK/install.out")"
  grep -qF '.claude/settings.json (rule' <<<"$apart" && ! grep -qF 'fx-executor' <<<"$apart" \
    && ok "it is listed as theirs, the engine's files are not" || bad "not listed apart" "$(grep -A8 WARNING "$WORK/install.out")"
else
  bad "install" "$(tail -8 "$WORK/install.out")"
fi

echo "one repository: the commit line takes the changed engine files"
p="$WORK/one repo"; git init -q "$p"
git -C "$p" config user.name t; git -C "$p" config user.email t@t
if install 2 "$p"; then
  helper="$p/.fulcrumaxe/engine/scripts/lib/add_installed.py"
  python3 "$helper" --root "$p" >/dev/null; git -C "$p" add -A; commit "$p" install
  # What an update changes: files that no longer match the installer's record.
  engine_file=.fulcrumaxe/engine/scripts/lib/add_installed.py
  for f in CLAUDE.md .claude/settings.json "$engine_file"; do printf '\n' >> "$p/$f"; done
  echo mine > "$p/notes.txt"
  line="$(python3 "$helper" --root "$p" --commit-command)"
  bash -c "$line" > "$WORK/add.out" 2>&1
  got="$(git -C "$p" show --name-only --format= HEAD | LC_ALL=C sort | tr '\n' ' ')"
  [ "$got" = ".claude/settings.json $engine_file CLAUDE.md " ] \
    && ok "exactly the changed engine files are committed" || bad "committed: $got" "$(cat "$WORK/add.out")"
  grep -qx '  CLAUDE.md' "$WORK/add.out" && ok "the files are named" || bad "not named" "$(cat "$WORK/add.out")"
  grep -q 'your own edits are in these.*CLAUDE.md' "$WORK/add.out" && ok "the person's edits are said" \
    || bad "edits not said" "$(cat "$WORK/add.out")"
else
  bad "install" "$(tail -8 "$WORK/install.out")"
fi

echo "the helper refuses what it must"
p="$WORK/h"; git init -q "$p"
printf '%s\n' .claude/ > "$p/.gitignore"
if install 2 "$p"; then
  grep -q 'Run: python3 .fulcrumaxe/engine/scripts/lib/add_installed.py' "$WORK/install.out" \
    && ok "hidden files are named with the command" || bad "no Run: line" "$(grep -A5 WARNING "$WORK/install.out")"
  before="$(cat "$p/.autonomous-team/engine-files.json")"
  install 2 "$p"
  [ "$before" = "$(cat "$p/.autonomous-team/engine-files.json")" ] && ok "a second install keeps the record" \
    || bad "a second install changed the record"
  # CLAUDE.md was created by the install; the person writes into it afterwards.
  echo 'my token: abc' >> "$p/CLAUDE.md"
  agent=".claude/agents/fx-executor.md"; rm "$p/$agent"; ln -s ../private "$p/$agent"
  mkdir -p "$p/.claude/dir" "$p/.claude/elsewhere" && echo x > "$p/.claude/dir/secret" && echo x > "$p/.claude/elsewhere/f"
  ln -s elsewhere "$p/.claude/link"
  echo x > "$WORK/outside"
  echo 'KEY=made-up' > "$p/.env"
  python3 - "$p/.autonomous-team/engine-files.json" "$WORK/outside" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
for bad in (".env", ".claude/dir", ".claude/link/f", sys.argv[2], "../outside", ".git/config"):
    d["created"].append({"path": bad, "sha256": None})
json.dump(d, open(sys.argv[1], "w"))
EOF
  python3 "$p/.fulcrumaxe/engine/scripts/lib/add_installed.py" --root "$p" > "$WORK/add.out" 2>&1 \
    || bad "add_installed failed" "$(cat "$WORK/add.out")"
  staged="$(git -C "$p" diff --cached --name-only)"
  empty "a changed file, a link, a folder and outside paths are not staged" \
    "$(grep -E '^CLAUDE\.md$|fx-executor\.md|secret|elsewhere|outside|^\.git/|^\.env$' <<<"$staged")"
  for why in 'CLAUDE.md (changed since it was installed)' "$agent (not a regular file)" \
             '.env (no content was recorded for it)' \
             '.claude/dir (not a regular file)' '.claude/link/f (a folder above it is a link)' \
             '../outside (not a plain path inside the project)'; do
    grep -qF "not added: $why" "$WORK/add.out" && ok "named: $why" || bad "not named: $why" "$(cat "$WORK/add.out")"
  done
else
  bad "install" "$(tail -8 "$WORK/install.out")"
fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
