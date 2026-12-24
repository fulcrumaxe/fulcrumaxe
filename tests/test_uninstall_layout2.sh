#!/usr/bin/env bash
# Uninstall on layout 2: a plain call changes nothing, only the engine goes, what
# is yours stays, a second project on the same computer is not touched, and a run
# stopped halfway can be finished by running it again.
set -uo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
W="$(readlink -f "$(mktemp -d)")"
trap 'chmod -R u+w "$W" 2>/dev/null; rm -rf "$W"' EXIT
mkdir -p "$W/bin" "$W/home" "$W/tmp"
printf '#!/bin/sh\necho "stub: no %s here" >&2\nexit 99\n' gh > "$W/bin/gh"
printf '#!/bin/sh\necho "stub: no %s here" >&2\nexit 99\n' claude > "$W/bin/claude"
chmod +x "$W/bin/gh" "$W/bin/claude"
export HOME="$W/home" TMPDIR="$W/tmp" GH_CONFIG_DIR="$W/ghcfg" PATH="$W/bin:$PATH"
export GIT_AUTHOR_NAME=ci GIT_AUTHOR_EMAIL=ci@example.invalid GIT_COMMITTER_NAME=ci GIT_COMMITTER_EMAIL=ci@example.invalid
unset CLAUDE_PROJECT_DIR GH_TOKEN GITHUB_TOKEN LOOP_BOOTSTRAP_LAYOUT GIT_DIR GIT_WORK_TREE

FAILED=0
check() { local label="$1"; shift; if "$@" >"$W/check.log" 2>&1; then echo "PASS: $label"; else echo "FAIL: $label"; sed 's/^/    /' "$W/check.log" | tail -15; FAILED=1; fi; }
tree() { (cd "$1" && find . -path ./.git -prune -o \( -type f -exec sha256sum {} + \) -o \( -type l -printf '%p -> %l\n' \) | LC_ALL=C sort); }

A="$W/a"; B="$W/b"
for P in "$A" "$B"; do
  mkdir -p "$P"; git init -q -b main "$P"
  printf '# my project\nMy own notes.\n' > "$P/CLAUDE.md"
  git -C "$P" add -A && git -C "$P" commit -q -m base
  bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$P" >"$W/boot.log" 2>&1 \
    || { echo "FAIL: install"; tail -25 "$W/boot.log"; exit 1; }
done
E="$A/.fulcrumaxe/engine"
# shared state of the same user that the other project relies on
mkdir -p "$HOME/.widget-state"; echo keep > "$HOME/.widget-state/state.db"

# what is the user's own
echo '# my change' >> "$E/fx_engine/api.py"
echo 'My text after the section.' >> "$A/CLAUDE.md"
echo mine > "$E/notes.txt"; echo mine > "$A/untracked.txt"
mkdir -p "$A/.autonomous-team"; echo record > "$A/.autonomous-team/record.jsonl"
echo outside > "$W/outside.txt"
ln -s "$W/outside.txt" "$E/my-link"
rm "$E/fx_engine/backup.py"; ln -s "$W/outside.txt" "$E/fx_engine/backup.py"
python3 - "$A/.claude/settings.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d.setdefault("hooks", {}).setdefault("PreToolUse", []).append(
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "echo my-own-hook"}]})
json.dump(d, open(sys.argv[1], "w"), indent=2)
EOF
B_BEFORE="$(tree "$B")"; HOME_BEFORE="$(tree "$HOME")"

# 1. a plain call, run from the installed copy while standing in the other project
A_BEFORE="$(tree "$A")"
(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC") > "$W/preview.log" 2>&1; rc=$?
check "plain call is a preview (exit 10)" test "$rc" = 10
check "plain call changes nothing" test "$(tree "$A")" = "$A_BEFORE"
check "preview names the edited file and where it would go" grep -q 'kept (edited): .fulcrumaxe/engine/fx_engine/api.py -- would be saved' "$W/preview.log"

# 2. stopped halfway: one folder refuses the delete
chmod a-w "$E/scripts/lib"
(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply) > "$W/half.log" 2>&1; rc=$?
chmod u+w "$E/scripts/lib"
check "the first run stops with an error" test "$rc" != 0 -a "$rc" != 10
check "after the stop no engine hook is left" bash -c '! grep -q "\.fulcrumaxe/engine" "$1"' _ "$A/.claude/settings.json"
(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply) > "$W/apply.log" 2>&1; rc=$?
check "the second run finishes (exit 0)" test "$rc" = 0

# 3. the engine is gone, everything else is there
left() { find "$E" \( -type f -o -type l \) ! -path '*/__pycache__/*' ! -path '*/.autonomous-team/*' -printf '%P\n' | LC_ALL=C sort; }
check "only your own files are left in the engine folder" test "$(left)" = "$(printf 'fx_engine/backup.py\nmy-link\nnotes.txt')"
check "the edited file is saved aside with your change" bash -c 'grep -q "^# my change" "$1"/.autonomous-team/uninstall-saved/*/.fulcrumaxe/engine/fx_engine/api.py' _ "$A"
check "your own hook is kept" grep -q 'echo my-own-hook' "$A/.claude/settings.json"
check "the engine section is gone" bash -c '! grep -q FULCRUMAXE "$1"' _ "$A/CLAUDE.md"
check "your CLAUDE.md text is kept" bash -c 'grep -q "My own notes." "$1" && grep -q "My text after the section." "$1"' _ "$A/CLAUDE.md"
check "untracked files and records are kept" test "$(cat "$A/untracked.txt" "$A/.autonomous-team/record.jsonl" "$E/notes.txt")" = "$(printf 'mine\nrecord\nmine')"
check "nothing behind a link was touched" test "$(cat "$W/outside.txt")" = outside
check "the second project is unchanged" test "$(tree "$B")" = "$B_BEFORE"
check "shared state in your home folder is unchanged" test "$(tree "$HOME")" = "$HOME_BEFORE"
exit $FAILED
