#!/usr/bin/env bash
# The process sweeps act only on processes started inside their own project.
# Two projects with the same install and look-alike processes; the engine copy
# of the first one sweeps. Needs /proc.
set -uo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill -9 "$p" 2>/dev/null; done; rm -rf "$T"; }
trap cleanup EXIT

FAILED=0
ok()  { echo "  PASS: $1"; }
bad() { echo "  FAIL: $1"; FAILED=1; }

[ -d /proc/self ] || { echo "NOT RUN: no /proc on this machine. Nothing was tested."; exit 77; }

mkdir -p "$T/mine/.fulcrumaxe/engine/scripts" "$T/mine/sub" "$T/theirs"
cp -r "$ENGINE/scripts/lib" "$ENGINE/scripts/reap-zombie-chromes.sh" "$T/mine/.fulcrumaxe/engine/scripts/"
git init -q "$T/mine"

# A stand-in for a test browser: the marker is in its command line.
# The reaper also sees every other browser on this machine, and must leave it.
fake() { ( cd "$1" && exec bash -c 'sleep 60; true' "puppeteer_dev_chrome_profile-fx-test" ) >/dev/null 2>&1 & PIDS+=($!); }
fake "$T/mine/sub"; OURS=$!
fake "$T/theirs";   THEIRS=$!
sleep 0.5

bash "$T/mine/.fulcrumaxe/engine/scripts/reap-zombie-chromes.sh" >/dev/null 2>&1
sleep 0.5
alive() { kill -0 "$1" 2>/dev/null && [ "$(awk '/^State:/{print $2}' "/proc/$1/status" 2>/dev/null)" != Z ]; }

alive "$OURS"   && bad "a browser of this project survived" || ok "a browser of this project is stopped"
alive "$THEIRS" && ok "another project's browser is left alone" || bad "another project's browser was killed"

# The watchdog: an orphaned test run from each project (dry run, signals nothing).
cp "$ENGINE/scripts/process-watchdog.sh" "$T/mine/.fulcrumaxe/engine/scripts/"
orphan() { # DIR TAG -> pid of a parentless process that calls itself pytest
  # Two statements: a `cd && ... &` list would hold this function's output open.
  ( cd "$1" || exit; setsid bash -c "exec -a pytest bash -c ': $2; sleep 60; true'" >/dev/null 2>&1 & )
  sleep 0.5
  pgrep -f ": $2;" | head -1
}
O_OURS="$(orphan "$T/mine/sub" "fx-sweep-ours-$$")"
O_THEIRS="$(orphan "$T/theirs" "fx-sweep-theirs-$$")"
PIDS+=($O_OURS $O_THEIRS)
OUT="$(PROCESS_WATCHDOG_MAX_AGE_SEC=0 bash "$T/mine/.fulcrumaxe/engine/scripts/process-watchdog.sh" 2>&1)"
echo "$OUT" | grep -q "PID $O_THEIRS .*SKIP: started outside this project" \
  && ok "another project's orphaned test run is skipped" || bad "another project's test run was a candidate"
if [ "$(ps -o ppid= -p "$O_OURS" | tr -d ' ')" = 1 ]; then
  echo "$OUT" | grep -q "PID $O_OURS .*DRY-RUN: would signal" \
    && ok "this project's orphaned test run is still found" || bad "this project's test run was missed"
else
  echo "  NOT RUN: orphans are not adopted by process 1 here"
fi

# The morning's stale-shell reaper, run on its own lines from start-the-day.sh
# with a `ps` that reports one old waiting shell from each project.
fake "$T/mine";   S_OURS=$!
fake "$T/theirs"; S_THEIRS=$!
sleep 0.5
mkdir -p "$T/bin"
printf '#!/bin/sh\necho "%s 01:00:00 bash -c until x; do sleep 5; done"\necho "%s 01:00:00 bash -c until x; do sleep 5; done"\n' \
  "$S_OURS" "$S_THEIRS" > "$T/bin/ps"
chmod +x "$T/bin/ps"
sed -n '/^# 6\. Reap stale polling shells/,/^# 7\. /p' "$ENGINE/scripts/start-the-day.sh" > "$T/reap.sh"
PATH="$T/bin:$PATH" bash -c 'set -uo pipefail; SCRIPT_DIR="$1"; source "$1/lib/project-root.sh"; source "$2"' \
  _ "$T/mine/.fulcrumaxe/engine/scripts" "$T/reap.sh" >/dev/null 2>&1
sleep 0.5
alive "$S_OURS"   && bad "this project's stale shell survived" || ok "this project's stale shell is stopped"
alive "$S_THEIRS" && ok "another project's shell is left alone" || bad "another project's shell was killed"

# A different project kept inside this one is not this project's either; a
# builder's worktree of this one (with its own copy of the install) is.
M="$T/mine"
G=(git -c user.name=ci -c user.email=ci@example.invalid)
"${G[@]}" -C "$M" commit -q --allow-empty -m base
"${G[@]}" -C "$M" worktree add -q "$M/builder" >/dev/null 2>&1 || bad "could not make a worktree"
mkdir -p "$M/builder/.fulcrumaxe/engine" "$M/repo-inside/src" "$M/installed-inside/.fulcrumaxe/engine"
git init -q "$M/repo-inside"
is_ours() { # DIR: what the sweeps would say about a process started there
  ( cd "$1" && exec sleep 30 ) >/dev/null 2>&1 & local pid=$!; PIDS+=("$pid")
  sleep 0.3
  bash -c 'source "$1/lib/project-root.sh" && source "$1/lib/own-process.sh" && fx_process_is_ours "$2"' \
    _ "$M/.fulcrumaxe/engine/scripts" "$pid"
}
is_ours "$M/sub"     && ok "a folder of this project is ours" || bad "a folder of this project was not ours"
is_ours "$M/builder" && ok "a builder's worktree is ours" || bad "a builder's worktree was not ours"
is_ours "$M/repo-inside/src"  && bad "a repository inside this project counts as ours" || ok "a repository inside this project is left alone"
is_ours "$M/installed-inside" && bad "a project installed inside this one counts as ours" || ok "a project installed inside this one is left alone"

exit "$FAILED"
