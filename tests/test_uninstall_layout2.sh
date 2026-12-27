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
# A hook of the person's own matcher and timeout that only runs an engine file.
d["hooks"]["PreToolUse"].append({"matcher": "Read", "hooks": [{"type": "command", "timeout": 7,
    "command": 'python3 "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine/hooks/sandbox.py"'}]})
json.dump(d, open(sys.argv[1], "w"), indent=2)
EOF
mkdir -p "$E/.venv"; echo x > "$E/.venv/marker"
# the browser server the engine added: a blocked run below must leave it, the real one takes it out
python3 -I "$E/scripts/lib/browser_check.py" on "$A" >"$W/browser.log" 2>&1 \
  && grep -q chrome-devtools "$A/.mcp.json" || { echo "FAIL: browser checks on"; cat "$W/browser.log"; exit 1; }
B_BEFORE="$(tree "$B")"; HOME_BEFORE="$(tree "$HOME")"

# each project has a snapshot timer; systemctl is a stand-in that only writes down its calls
printf '#!/bin/sh\necho "$@" >> "%s"\n' "$W/systemctl.log" > "$W/bin/systemctl"; chmod +x "$W/bin/systemctl"
export XDG_CONFIG_HOME="$W/config"; U="$XDG_CONFIG_HOME/systemd/user"; mkdir -p "$U"
for p in a b; do
  printf '# fx-project=%s\n[Service]\n' "$W/$p" > "$U/loop-snapshot-refresh-$p.service"
  echo '[Timer]' > "$U/loop-snapshot-refresh-$p.timer"
done
UNITS_BEFORE="$(tree "$U")"

# 1. a plain call, run from the installed copy while standing in the other project
A_BEFORE="$(tree "$A")"
(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC") > "$W/preview.log" 2>&1; rc=$?
check "plain call is a preview (exit 10)" test "$rc" = 10
check "plain call changes nothing" test "$(tree "$A")" = "$A_BEFORE"
check "preview names the edited file and where it would go" grep -q 'kept (edited): .fulcrumaxe/engine/fx_engine/api.py -- would be saved' "$W/preview.log"

check "preview lists the files it would remove" grep -qx '  .fulcrumaxe/engine/scripts/start-the-day.sh' "$W/preview.log"
check "preview prints the hook it would take out" grep -q '"timeout": 7' "$W/preview.log"
check "preview names the state folder it keeps" grep -q "not touched: the engine's state folder outside the project: " "$W/preview.log"

# 2. whatever could stop it halfway is looked at first: nothing changes
blocked() { # <what the message must say> [project] [the uninstall script]
  local before rc p="${2:-$A}"
  before="$(tree "$p")"
  # timeout ends the whole process group: a hung open leaves no process behind.
  (cd "$B" && timeout -k 5 120 bash "${3:-$E/scripts/uninstall-engine.sh}" --engine-root "$SRC" ${2:+--repo-root "$2"} --apply) > "$W/blocked.log" 2>&1; rc=$?
  [ "$rc" = 20 ] || { echo "exit $rc"; cat "$W/blocked.log"; return 1; }
  grep -qF -- "$1" "$W/blocked.log" || { cat "$W/blocked.log"; return 1; }
  [ "$(tree "$p")" = "$before" ] || { echo "the project changed"; return 1; }
  ! grep -q Traceback "$W/blocked.log" || { cat "$W/blocked.log"; return 1; }
}
own_hook() { # <settings file> <command>: the file holds this one hook
  python3 -c 'import json,sys; json.dump({"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": sys.argv[2]}]}]}}, open(sys.argv[1], "w"))' "$1" "$2"
}
S="$A/.claude/settings.json"; cp "$S" "$W/settings.good"
chmod a-w "$E/scripts/lib"; check "a read-only engine folder stops it first" blocked "scripts/lib is read-only"; chmod u+w "$E/scripts/lib"
chmod a-w "$A"; check "a read-only project stops it first" blocked "the project folder is read-only"; chmod u+w "$A"
chmod a-w "$S"; check "read-only settings stop it first" blocked "settings.json cannot be written"; chmod u+w "$S"
echo '{ not json' > "$S"; check "invalid settings stop it first" blocked "is not valid JSON"; cp "$W/settings.good" "$S"
mv "$S" "$W/settings.linked"; ln -s "$W/settings.linked" "$S"
check "linked settings stop it first" blocked "is a symbolic link"; rm "$S"; cp "$W/settings.good" "$S"
python3 - "$S" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d["hooks"]["PreToolUse"].append({"matcher": "Write", "hooks": [{"type": "command",
    "command": 'echo mine && python3 "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine/hooks/sandbox.py"'}]})
json.dump(d, open(sys.argv[1], "w"), indent=2)
EOF
check "an engine file run from your own command stops it first" blocked "inside a command of your own"
cp "$W/settings.good" "$S"
L="$A/.claude/settings.local.json"
for own in 'cd "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine" && python3 -m fx_engine.team_status' \
           'PYTHONPATH="$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine" python3 mine.py' \
           'D="$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine"; python3 $D/hooks/sandbox.py' \
           'python3 "${CLAUDE_PROJECT_DIR:-.}/.fulcrumaxe/engine/hooks/sandbox.py"' \
           'python3 "$PWD/.fulcrumaxe/engine/hooks/sandbox.py"' \
           'python3 "$(git rev-parse --show-toplevel)/.fulcrumaxe/engine/hooks/sandbox.py"' \
           'python3 "$CLAUDE_PROJECT_DIR/./.fulcrumaxe/engine/hooks/sandbox.py"' \
           'python3 "$CLAUDE_PROJECT_DIR//.fulcrumaxe/engine/hooks/sandbox.py"' \
           'cd .fulcrumaxe/engine/hooks && python3 sandbox.py' \
           "python3 \"$W/linked-a/.fulcrumaxe/engine/hooks/sandbox.py\""; do
  [ -L "$W/linked-a" ] || ln -s "$A" "$W/linked-a"
  own_hook "$L" "$own"
  check "your command naming the engine folder stops it first: $own" blocked "names the engine folder inside a command of your own"
done
rm "$L"
mkfifo "$L"; check "a pipe as local settings stops it, without hanging" blocked "not a regular file"; rm "$L"
mkfifo "$W/pipe"; ln -s "$W/pipe" "$L"; check "a link to a pipe does too" blocked "is a symbolic link"; rm "$L"
: > "$L"
(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC") > "$W/empty.log" 2>&1; rc=$?
check "empty local settings do not block" test "$rc" = 10
rm "$L"
SV="$A/.autonomous-team/uninstall-saved"; mkdir -p "$A/.autonomous-team"
echo x > "$SV"; check "the saved folder as a plain file stops it" blocked "uninstall-saved is not a folder"; rm "$SV"
mkfifo "$SV"; check "and as a pipe" blocked "uninstall-saved is not a folder"; rm "$SV"
mkdir "$SV"; chmod a-w "$SV"; check "and read-only" blocked "uninstall-saved cannot be written to"; chmod u+w "$SV"; rmdir "$SV"

check "no preview or stopped run touched a timer" test "$(tree "$U")" = "$UNITS_BEFORE" -a ! -e "$W/systemctl.log"

(cd "$B" && bash "$E/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply) > "$W/apply.log" 2>&1; rc=$?
check "the run finishes (exit 0)" test "$rc" = 0
check "this project's timer is stopped and its units are gone" bash -c 'grep -qx -- "--user disable --now loop-snapshot-refresh-a.timer" "$1" && ! ls "$2"/loop-snapshot-refresh-a.* && grep -q "loop-snapshot-refresh-a.timer: removed" "$3"' _ "$W/systemctl.log" "$U" "$W/apply.log"
check "the other project's timer is left alone" bash -c 'test -f "$2"/loop-snapshot-refresh-b.service && test -f "$2"/loop-snapshot-refresh-b.timer && ! grep -q refresh-b "$1"' _ "$W/systemctl.log" "$U"
check "no hook of the engine is left" bash -c '! grep -q "\.fulcrumaxe/engine" "$1"' _ "$S"
check "the hook with your matcher and timeout is printed as removed" grep -q 'settings.json: removed PreToolUse "Read": .*"timeout": 7' "$W/apply.log"
check "a copy of the settings was saved as they were" bash -c 'cmp -s "$1" "$2"/.autonomous-team/uninstall-saved/*/.claude/settings.json' _ "$W/settings.good" "$A"
check "the copy's path is printed" grep -q 'copy saved as .autonomous-team/uninstall-saved/.*/.claude/settings.json' "$W/apply.log"
check "git ignores every saved copy" bash -c 'cd "$1" && n=0; while read -r f; do git check-ignore -q "$f" || exit 1; n=$((n+1)); done < <(find .autonomous-team/uninstall-saved -type f); [ "$n" -gt 2 ]' _ "$A"
check "the ignore lines stay while a .venv they hide stays" grep -q 'AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START' "$A/.gitignore"
check "and the reason is said" grep -q 'because it hides' "$W/apply.log"

# 3. the engine is gone, everything else is there
left() { find "$E" \( -type f -o -type l \) ! -path '*/__pycache__/*' ! -path '*/.autonomous-team/*' ! -path "$E/.venv/*" -printf '%P\n' | LC_ALL=C sort; }
check "only your own files are left in the engine folder" test "$(left)" = "$(printf 'fx_engine/backup.py\nmy-link\nnotes.txt')"
check "the edited file is saved aside with your change" bash -c 'grep -q "^# my change" "$1"/.autonomous-team/uninstall-saved/*/.fulcrumaxe/engine/fx_engine/api.py' _ "$A"
check "the browser server the engine added is gone" test ! -e "$A/.mcp.json"
check "your own hook is kept" grep -q 'echo my-own-hook' "$A/.claude/settings.json"
check "the engine section is gone" bash -c '! grep -q FULCRUMAXE "$1"' _ "$A/CLAUDE.md"
check "your CLAUDE.md text is kept" bash -c 'grep -q "My own notes." "$1" && grep -q "My text after the section." "$1"' _ "$A/CLAUDE.md"
check "untracked files and records are kept" test "$(cat "$A/untracked.txt" "$A/.autonomous-team/record.jsonl" "$E/notes.txt")" = "$(printf 'mine\nrecord\nmine')"
check "nothing behind a link was touched" test "$(cat "$W/outside.txt")" = outside
check "the second project is unchanged" test "$(tree "$B")" = "$B_BEFORE"
check "shared state in your home folder is unchanged" test "$(tree "$HOME")" = "$HOME_BEFORE"

# 4. a fresh install taken straight out again: no engine folder, no engine hook, and
# settings written the person's own way keep every byte of theirs
C="$W/c"; mkdir -p "$C"; git init -q -b main "$C"
git -C "$C" commit -q --allow-empty -m base
whole() { (cd "$1" && find . \( -path ./.git -o -path ./.autonomous-team \) -prune -o -type d -print -o -type f -exec sha256sum {} + | LC_ALL=C sort); }
D="$W/d"; mkdir -p "$D"; git init -q -b main "$D"
printf '# mine\n' > "$D/CLAUDE.md"; printf 'dist/\n' > "$D/.gitignore"
git -C "$D" add -A; git -C "$D" commit -q -m base
for P in "$C" "$D"; do
  before="$(whole "$P")"
  bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$P" >"$W/boot.log" 2>&1 \
    || { echo "FAIL: install"; tail -25 "$W/boot.log"; exit 1; }
  bash "$P/.fulcrumaxe/engine/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply > "$W/whole.log" 2>&1; rc=$?
  check "untouched install, out again (exit 0): ${P##*/}" test "$rc" = 0
  check "nothing is said to be unverified: ${P##*/}" bash -c '! grep -q "cannot vouch" "$1"' _ "$W/whole.log"
  check "the project is as before the install: ${P##*/}" diff <(printf '%s\n' "$before") <(whole "$P")
  [ "${P##*/}" != c ] || check "the emptied files the install made are kept aside" \
    bash -c 'cd "$1"/.autonomous-team/uninstall-saved/*/emptied && test -f CLAUDE.md -a -f .gitignore -a -f .claude/settings.json' _ "$P"
  rm -rf "$P/.autonomous-team"
done
bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$C" >"$W/boot.log" 2>&1 \
  || { echo "FAIL: install"; tail -25 "$W/boot.log"; exit 1; }
python3 - "$C/.claude/settings.json" "$W/expected.json" <<'EOF'
import json, sys
def ours(path):
    return json.dumps({"type": "command", "command": 'python3 "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine/hooks/' + path + '"'})
mine = '{"type":"command",   "command":"echo mine"}'
head = '{\r\n\t"env": {"A":"1",  "B": [1,2]},\r\n  "hooks": {\r\n    "PreToolUse": [\r\n      '
kept = '{"matcher":"Bash", "hooks":[' + mine
tail = ']}\r\n    ]\r\n  },\r\n\t\t"model" :"x"  }'
before = (head + '{"matcher": "Edit", "hooks": [' + ours("sandbox.py") + ']},\r\n      '
          + kept + ', ' + ours("sandbox.py") + ']}\r\n    ],\r\n    "SubagentStop": [\r\n      {"matcher": ".*", "hooks": ['
          + ours("discussion_outbox_stop.py") + tail)
open(sys.argv[1], "w", newline="").write(before)
open(sys.argv[2], "w", newline="").write(head + kept + ']}\r\n    ]\r\n  },\r\n\t\t"model" :"x"  }')
EOF
bash "$C/.fulcrumaxe/engine/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply > "$W/fresh.log" 2>&1; rc=$?
check "a fresh install comes out (exit 0)" test "$rc" = 0
check "the engine folder is gone" test ! -e "$C/.fulcrumaxe"
check "settings are byte for byte yours" cmp "$W/expected.json" "$C/.claude/settings.json"
check "your hooks are said to stay" grep -q 'not touched: 1 hook(s) of your own in .claude/settings.json' "$W/fresh.log"

# 5. a hook written while the run is going, into a file that had none at the first look.
# The engine checkout's browser helper runs between the two, so a copy of it writes one.
R="$W/race-engine"; F="$W/f"; mkdir -p "$R" "$F"
tar -C "$SRC" --exclude=./.git --exclude=node_modules -cf - . | tar -C "$R" -xf -
cat > "$R/scripts/lib/browser_check.py" <<'EOF'
import json, sys
if "--dry-run" not in sys.argv:
    command = 'python3 "$CLAUDE_PROJECT_DIR/.fulcrumaxe/engine/hooks/sandbox.py"'
    hooks = {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": command}]}]}
    with open(sys.argv[-1] + "/.claude/settings.local.json", "w") as f:
        json.dump({"hooks": hooks}, f)
EOF
git init -q -b main "$F"; git -C "$F" commit -q --allow-empty -m base
bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$F" >"$W/boot.log" 2>&1 \
  || { echo "FAIL: install"; tail -25 "$W/boot.log"; exit 1; }
bash "$F/.fulcrumaxe/engine/scripts/uninstall-engine.sh" --engine-root "$R" --apply > "$W/race.log" 2>&1; rc=$?
check "a hook added meanwhile stops it (exit 20)" test "$rc" = 20
check "and it says so" grep -q 'settings.local.json changed while this was running' "$W/race.log"
check "and that the hooks are already out" grep -q 'hooks are already out of your settings.*run this again to finish' "$W/race.log"
check "no engine file has gone" test -f "$F/.fulcrumaxe/engine/hooks/sandbox.py" -a -f "$F/.fulcrumaxe/engine/scripts/start-the-day.sh"
bash "$F/.fulcrumaxe/engine/scripts/uninstall-engine.sh" --engine-root "$SRC" --apply > "$W/race.log" 2>&1; rc=$?
check "run again, it finishes" test "$rc" = 0 -a ! -e "$F/.fulcrumaxe"

# 6. layout 1 has no folder name of the engine's own: any spelling before the file
# name counts, and so does changing into its folder first
O="$W/o"; mkdir -p "$O"; git init -q -b main "$O"; git -C "$O" commit -q --allow-empty -m base
bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 1 "$O" >"$W/boot.log" 2>&1 \
  || { echo "FAIL: install, layout 1"; tail -25 "$W/boot.log"; exit 1; }
for own in 'python3 "${CLAUDE_PROJECT_DIR:-.}/hooks/sandbox.py"' \
           'python3 "$PWD/hooks/sandbox.py"' \
           'python3 "$(git rev-parse --show-toplevel)/hooks/sandbox.py"' \
           'python3 "$CLAUDE_PROJECT_DIR/./hooks//sandbox.py"' \
           'cd "$CLAUDE_PROJECT_DIR/hooks" && python3 sandbox.py' \
           'python3 "$CLAUDE_PROJECT_DIR/hooks"/sandbox.py' \
           'env -C "$CLAUDE_PROJECT_DIR/hooks" python3 sandbox.py' \
           'cd scripts && bash lib/project-root.sh'; do
  own_hook "$O/.claude/settings.local.json" "$own"
  check "layout 1, your command stops it first: $own" blocked "inside a command of your own" "$O" "$O/scripts/uninstall-engine.sh"
done
own_hook "$O/.claude/settings.local.json" 'python3 my-hooks/sandbox.py'
bash "$O/scripts/uninstall-engine.sh" --engine-root "$SRC" --repo-root "$O" > "$W/o.log" 2>&1; rc=$?
check "layout 1, a look-alike of your own does not stop it" test "$rc" = 10

# 7. a first run that keeps something rewrites the manifest; the next one still
# knows which root files the install made
G="$W/g"; mkdir -p "$G"; git init -q -b main "$G"; git -C "$G" commit -q --allow-empty -m base
bash "$SRC/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$G" >"$W/boot.log" 2>&1 \
  || { echo "FAIL: install"; tail -25 "$W/boot.log"; exit 1; }
echo 'my change' >> "$G/.claude/agents/fx-executor.md"; mkdir "$G/.venv"; echo x > "$G/.venv/marker"
bash "$SRC/scripts/uninstall-engine.sh" --engine-root "$SRC" --repo-root "$G" --apply > "$W/g.log" 2>&1; rc=$?
check "a run that keeps an edited card finishes" test "$rc" = 0 -a -f "$G/.claude/agents/fx-executor.md" -a -f "$G/.gitignore"
rm -r "$G/.venv"
bash "$SRC/scripts/uninstall-engine.sh" --engine-root "$SRC" --repo-root "$G" --apply > "$W/g.log" 2>&1; rc=$?
check "the second run still removes the ignore file the install made" test "$rc" = 0 -a ! -e "$G/.gitignore"
exit $FAILED
