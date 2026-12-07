#!/usr/bin/env bash
# tests/test_coldstart_layout2.sh -- coldstart-unified.sh and coldstart.sh on a
# FRESH repo with no layout pin: the installer writes layout 2, the ordering gate
# must accept it, and the repo-identity guard must read the fx-executor.md card.
# A second case pins layout 1 and runs the same flow, so the legacy path stays
# covered.
#
# No network: gh is a stub (first on PATH, a real gh never runs) that fails every
# call except `auth status`; the engine is a throwaway copy with no package
# manifests and a stub .venv, so the dependency step installs nothing.
# HARD RULE: no `claude`, no /loop.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/coldstart-l2.XXXXXX")"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }

mkdir -p "$T/bin" "$T/eng"
cat > "$T/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ "${1:-} ${2:-}" = "auth status" ] && exit 0
# the repo-visibility check: the account can see acme/widget
[ "${1:-} ${2:-}" = "api repos/acme/widget" ] && { echo acme/widget; exit 0; }
exit 1
STUB
chmod +x "$T/bin/gh"
for d in .claude scripts loop-bootstrap fx_engine hooks agents commands open-source engine schemas templates; do
  [[ -e "$REPO_ROOT/$d" ]] && cp -r "$REPO_ROOT/$d" "$T/eng/$d"
done
cp "$REPO_ROOT/requirements.txt" "$T/eng/" 2>/dev/null || true
mkdir -p "$T/eng/.venv/bin"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/eng/.venv/bin/python3"; chmod +x "$T/eng/.venv/bin/python3"

run_case() { # name layout-pin("" for none)
  local name="$1" pin="$2" dir="$T/$1"
  mkdir -p "$dir/repo" "$dir/root" "$dir/home"
  git -C "$dir/repo" init -q -b main
  git -C "$dir/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  git -C "$dir/repo" remote add origin https://github.com/acme/widget.git
  (
    unset LOOP_BOOTSTRAP_LAYOUT
    [[ -n "$pin" ]] && export LOOP_BOOTSTRAP_LAYOUT="$pin"
    exec 0</dev/null
    timeout 300 env HOME="$dir/home" COLDSTART_STATE_ROOT="$dir/root" PATH="$T/bin:$PATH" \
      GH_TOKEN=invalid GITHUB_TOKEN=invalid GH_HOST=invalid.localhost BOOTSTRAP_SKIP_TEAMLOG=1 \
      bash "$T/eng/scripts/coldstart-unified.sh" --repo acme/widget --path "$dir/repo" --name widget --mode existing \
      > "$dir/out.log" 2>&1
  )
  echo $? > "$dir/rc"
  # coldstart-unified's provisioning half cannot take flag values (--phase), so
  # run the provisioning step itself on the populated repo. The interactive path
  # (--non-interactive skips it) is where the repo-identity guard reads the card.
  (
    exec 0</dev/null
    timeout 300 env HOME="$dir/home" COLDSTART_STATE_ROOT="$dir/root" PATH="$T/bin:$PATH" \
      GH_TOKEN=invalid GITHUB_TOKEN=invalid GH_HOST=invalid.localhost \
      bash "$T/eng/scripts/coldstart.sh" --phase provision --path "$dir/repo" --name widget --mode existing \
      > "$dir/cs.log" 2>&1
  )
  echo $? > "$dir/cs.rc"
}

AGREE="repo identity agrees across project.json, config.json, and agent cards: acme/widget"

echo "--- fresh repo, no pin: layout 2 ---"
run_case l2 ""
D="$T/l2"
check "no ordering-gate failure" bash -c '! grep -q "ordering gate failed" "$1"' _ "$D/out.log"
check "ordering gate passed" grep -q "ordering gate passed" "$D/out.log"
check "no repo-identity disagreement" bash -c '! grep -q "repo identity disagrees" "$1"' _ "$D/cs.log"
check "identity guard read the fx- card" grep -q "$AGREE" "$D/cs.log"
check "engine under .fulcrumaxe/engine" test -d "$D/repo/.fulcrumaxe/engine/fx_engine"
check "no root fx_engine/" test ! -e "$D/repo/fx_engine"
check "fx-executor.md installed" test -f "$D/repo/.claude/agents/fx-executor.md"
# The run then stops at the boss-login guard (no interview answered it); that is
# past the identity guard and not what this suite covers.

echo "--- fresh repo, pinned to layout 1: still works ---"
run_case l1 1
D="$T/l1"
check "layout 1: ordering gate passed" grep -q "ordering gate passed" "$D/out.log"
check "layout 1: identity guard agrees" grep -q "$AGREE" "$D/cs.log"
check "layout 1: engine at the root" test -d "$D/repo/fx_engine" -a ! -e "$D/repo/.fulcrumaxe"

echo ""
echo "coldstart layout 2: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
