#!/usr/bin/env bash
# tests/test_bootstrap_deps.sh - scripts/bootstrap-deps.sh treats ts-backend/
# as optional: without bun it is skipped (one line, exit 0); with bun it is
# installed as before; --dry-run shows the skip; another component failing
# still fails the run. npm and bun are logging stubs; no network.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  [OK] $1";   PASS=$((PASS + 1)); }
bad() { echo "  [FAIL] $1"; FAIL=$((FAIL + 1)); }

T="$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-deps.XXXXXX")"
trap 'rm -rf "$T"' EXIT

SKIP_LINE='[bootstrap-deps] ts-backend/: skipped (TypeScript backend; bun not installed)'

mkdir -p "$T/nobun" "$T/withbun"
for tool in bash env dirname ls cat mkdir rm date basename cksum mktemp mv cp; do
  p="$(command -v "$tool")" && { ln -s "$p" "$T/nobun/$tool"; ln -s "$p" "$T/withbun/$tool"; }
done
mk_stub() { # dir name rc
  cat > "$1/$2" <<STUB
#!/usr/bin/env bash
echo "$2 \$* (cwd=\$(basename "\$PWD"))" >> "$T/calls.log"
exit ${3:-0}
STUB
  chmod +x "$1/$2"
}
mk_stub "$T/nobun" npm 0
mk_stub "$T/withbun" npm 0
mk_stub "$T/withbun" bun 0

new_repo() {
  R="$T/repo"; rm -rf "$R"; mkdir -p "$R/scripts" "$R/dashboard" "$R/ts-backend"
  cp "$REPO_ROOT/scripts/bootstrap-deps.sh" "$R/scripts/"
  echo '{}' > "$R/dashboard/package.json"
  echo '{}' > "$R/ts-backend/package.json"
  : > "$R/ts-backend/bun.lock"
  : > "$T/calls.log"
}
run() { # pathdir args...
  local d="$1"; shift
  OUT="$(PATH="$d" bash "$R/scripts/bootstrap-deps.sh" "$@" 2>&1)"; RC=$?
}

echo "bun absent"
new_repo; run "$T/nobun"
[[ $RC -eq 0 ]] && ok "exit 0" || bad "exit $RC: $OUT"
[[ "$(grep -cxF "$SKIP_LINE" <<<"$OUT")" -eq 1 ]] && ok "exactly one skip line" || bad "skip line: $OUT"
grep -q 'ERROR' <<<"$OUT" && bad "unexpected ERROR" || ok "no error"
grep -q '^npm .*(cwd=dashboard)' "$T/calls.log" && ok "dashboard still installed" || bad "dashboard not installed"
grep -q 'ts-backend' "$T/calls.log" && bad "ts-backend was installed" || ok "ts-backend not installed"

echo "bun present"
new_repo; run "$T/withbun"
[[ $RC -eq 0 ]] && ok "exit 0" || bad "exit $RC: $OUT"
grep -q '^bun install (cwd=ts-backend)' "$T/calls.log" && ok "bun install called" || bad "bun install not called"
grep -qF "$SKIP_LINE" <<<"$OUT" && bad "skip line printed" || ok "no skip line"

echo "dry run, bun absent"
new_repo; run "$T/nobun" --dry-run
[[ $RC -eq 0 ]] && ok "exit 0" || bad "exit $RC"
grep -qxF "$SKIP_LINE" <<<"$OUT" && ok "skip line shown" || bad "skip line missing: $OUT"
[[ ! -s "$T/calls.log" ]] && ok "nothing installed" || bad "dry run ran a command"

echo "another component failing still fails"
new_repo; mk_stub "$T/nobun" npm 1; run "$T/nobun"
[[ $RC -ne 0 ]] && ok "non-zero exit" || bad "exit 0 despite npm failure"
grep -qF 'ERROR' <<<"$OUT" && ok "error reported" || bad "no error line"
grep -qxF "$SKIP_LINE" <<<"$OUT" && ok "skip still printed" || bad "skip line missing"
mk_stub "$T/nobun" npm 0

echo "bun present but failing still fails"
new_repo; mk_stub "$T/withbun" bun 1; run "$T/withbun"
[[ $RC -ne 0 ]] && ok "non-zero exit" || bad "exit 0 despite bun failure"

echo "a node install counts only when it ended well"
new_repo; : > "$R/dashboard/package-lock.json"; mkdir -p "$R/dashboard/node_modules/.bin"
: > "$R/dashboard/node_modules/.bin/left-over"
nrun() { : > "$T/calls.log"; run "$T/nobun"; CALLS="$(grep '^npm' "$T/calls.log")"; }
# The comparison with the lock file passes; the install itself fails.
printf '#!/usr/bin/env bash\necho "npm $*" >> "%s"\n[[ "$1" == ci ]]\n' "$T/calls.log" > "$T/nobun/npm"; chmod +x "$T/nobun/npm"; nrun
[[ $RC -ne 0 && "$CALLS" == *$'\n'"npm install --no-save"* ]] && ok "a left-over node_modules is not done, and is not emptied" \
  || bad "rc=$RC calls=$CALLS"
[[ -f "$R/dashboard/node_modules/.bin/left-over" && ! -e "$R/dashboard/node_modules/.fx-deps-installed" ]] \
  && ok "kept, no marker" || bad "node_modules or marker wrong"
mk_stub "$T/nobun" npm 0; nrun; [[ $RC -eq 0 && -n "$CALLS" ]] && ok "installed on the next run" || bad "rc=$RC $OUT"
nrun; [[ $RC -eq 0 && -z "$CALLS" ]] && ok "then skipped" || bad "rc=$RC calls=$CALLS"
echo changed > "$R/dashboard/package-lock.json"; nrun
[[ -n "$CALLS" ]] && ok "a new lockfile installs again" || bad "lockfile change skipped"
rm -rf "$R/dashboard/node_modules"; nrun
[[ "$CALLS" == "npm ci "* ]] && ok "a fresh folder still uses npm ci" || bad "calls=$CALLS"
# An npm that, like the real one, refuses "ci --dry-run" for a stale lock file
# and takes "install --no-save" all the same.
mkdir -p "$R/dashboard/node_modules"; echo newer > "$R/dashboard/package-lock.json"
printf '#!/usr/bin/env bash\necho "npm $*" >> "%s"\n[[ "$*" != "ci --dry-run --ignore-scripts" ]]\n' "$T/calls.log" > "$T/nobun/npm"
rm -f "$R/dashboard/node_modules/.fx-deps-installed"; nrun
[[ $RC -ne 0 && "$CALLS" == "npm ci --dry-run --ignore-scripts" ]] && grep -q 'do not agree' <<<"$OUT" \
  && ok "a lock file that does not match stops the run" || bad "rc=$RC calls=$CALLS $OUT"
mk_stub "$T/nobun" npm 0

echo "a python install counts only when it ended well"
# A python3 whose "-m venv" makes a venv with a pip of its own. Like the real
# pip, its --dry-run exits 0 although nothing is installed; "install" exits with
# the code in $T/pip.rc.
cat > "$T/nobun/python3" <<STUB
#!/usr/bin/env bash
case "\$*" in
  "-m venv "*) mkdir -p "\$3/bin"; : > "\$3/pyvenv.cfg"; cp "$T/venv-pip" "\$3/bin/pip"; cp "$T/venv-pip" "\$3/bin/python3" ;;
esac
STUB
cat > "$T/venv-pip" <<STUB
#!/usr/bin/env bash
case "\$*" in
  *--dry-run*) exit 0 ;;
  *"install -r"*) echo pip-install >> "$T/calls.log"; exit "\$(cat "$T/pip.rc")" ;;
esac
STUB
chmod +x "$T/nobun/python3" "$T/venv-pip"
installs() { grep -c '^pip-install' "$T/calls.log"; }
again() { : > "$T/calls.log"; run "$T/nobun" "$@"; }
want() { # rc installs label
  [[ $RC -eq $1 && "$(installs)" -eq $2 ]] && ok "$3" || bad "$3: rc=$RC installs=$(installs): $OUT"
}

new_repo; echo "requests" > "$R/requirements.txt"; M="$R/.venv/.fx-deps-installed"
echo 1 > "$T/pip.rc"; again; want 1 1 "a failed install fails the run"
again; want 1 1 "and is tried again"
[[ ! -e "$M" && -x "$R/.venv/bin/python3" ]] && ok "no marker, .venv kept" || bad "marker or .venv wrong"
echo 0 > "$T/pip.rc"; again; want 0 1 "a venv without a marker is installed, whatever a dry run says"
again; want 0 0 "then skipped"
echo "rich" >> "$R/requirements.txt"; again; want 0 1 "new requirements install again"
echo "six" > "$R/requirements-fulcrumaxe.txt"; again; want 0 1 "so does the engine's second list"
echo keep > "$T/target"; rm "$M"; ln -s "$T/target" "$M"
again; want 0 1 "a linked marker does not count"
[[ "$(cat "$T/target")" == keep && -f "$M" && ! -L "$M" ]] && ok "and is not written through" || bad "link followed"
rm "$M"; again --dry-run; want 0 0 "--dry-run runs no pip"
# A moved project: .venv/bin/pip no longer starts.
printf '#!/nowhere/python3\n' > "$R/.venv/bin/pip"; again; want 0 1 "a venv whose pip script is broken still installs"

echo "coldstart says at its end that Python was not checked"
warned() {
  REPO_ROOT="$R" bash -c 'eval "$(sed -n "/^# The dependency step passed;/,/^fi/p" "$1")"' x "$REPO_ROOT/scripts/coldstart.sh" 2>&1
}
grep -q 'may not run' <<<"$(warned)" && bad "warned although installed" || ok "quiet when installed"
rm "$M"; grep -q 'may not run' <<<"$(warned)" && ok "warns without the marker" || bad "no warning"

echo ""
echo "passed: $PASS failed: $FAIL"
[[ $FAIL -eq 0 ]]
