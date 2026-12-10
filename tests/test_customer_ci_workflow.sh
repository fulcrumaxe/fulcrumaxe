#!/usr/bin/env bash
# tests/test_customer_ci_workflow.sh — the generated CI pipeline for customer
# repos that have none (scripts/lib/customer-ci-workflow.py) and its install
# step in loop-bootstrap/bootstrap.sh.
#
# Run: bash tests/test_customer_ci_workflow.sh
set -uo pipefail
export FX_FORBID_MODEL_CALLS=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN="$REPO_ROOT/scripts/lib/customer-ci-workflow.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0
ok()  { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $1"; [ -n "${2:-}" ] && echo "        $2"; FAIL=$((FAIL + 1)); }
expect_eq() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$3', got '$2'"; fi; }
has()  { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else bad "$1" "missing '$3'"; fi; }
hasnt(){ if printf '%s' "$2" | grep -qF -- "$3"; then bad "$1" "unexpected '$3'"; else ok "$1"; fi; }

mk() { rm -rf "$WORK/$1"; mkdir -p "$WORK/$1"; echo "$WORK/$1"; }

echo "=== node project ==="
D="$(mk node)"
echo '{"name":"x","engines":{"node":">=20"},"scripts":{"test":"node --test"}}' > "$D/package.json"
echo '{"lockfileVersion":3}' > "$D/package-lock.json"
OUT="$(python3 "$GEN" "$D")"; RC=$?
expect_eq "node: exit 0" "$RC" "0"
has "node: stable check name" "$OUT" "name: fulcrumaxe-ci / test"
has "node: pull_request only" "$OUT" "  pull_request:"
hasnt "node: no push trigger" "$OUT" "push:"
hasnt "node: no pull_request_target" "$OUT" "pull_request_target"
has "node: base branch filter" "$OUT" "branches: [main]"
has "node: read-only token" "$OUT" "contents: read"
has "node: concurrency cancels old runs" "$OUT" "cancel-in-progress: true"
has "node: concurrency group" "$OUT" 'group: fulcrumaxe-ci-${{ github.event.pull_request.number }}'
has "node: ubuntu only" "$OUT" "runs-on: ubuntu-latest"
has "node: timeout 10" "$OUT" "timeout-minutes: 10"
has "node: engines version" "$OUT" "node-version: '>=20'"
has "node: lockfile cache" "$OUT" "cache: npm"
has "node: npm ci" "$OUT" "npm ci"
has "node: same command as Gate 1" "$OUT" "npm test"
hasnt "node: no secrets" "$OUT" "secrets."
if printf '%s' "$OUT" | grep -E '^\s*(- )?uses:' | grep -vqE '@[0-9a-f]{40}( |$)'; then bad "node: every action pinned to a SHA"; else ok "node: every action pinned to a SHA"; fi
if printf '%s' "$OUT" | python3 -c 'import sys,yaml; yaml.safe_load(sys.stdin)' 2>/dev/null || ! python3 -c 'import yaml' 2>/dev/null; then ok "node: parses as YAML"; else bad "node: parses as YAML"; fi
OUT="$(python3 "$GEN" "$D" --timeout-minutes 25 --default-branch develop)"
has "node: timeout override" "$OUT" "timeout-minutes: 25"
has "node: default branch override" "$OUT" "branches: [develop]"
python3 "$GEN" "$D" --default-branch 'x]; evil: [' >/dev/null 2>&1; expect_eq "node: unsafe branch name refused" "$?" "2"

echo "=== default branch comes from the target repo ==="
D="$(mk master)"; git init -q -b master "$D"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
has "master repo: branches [master]" "$(python3 "$GEN" "$D")" "branches: [master]"
D="$(mk trunk)"; git init -q -b feature-x "$D"
git -C "$D" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
has "origin/HEAD wins over the current branch" "$(python3 "$GEN" "$D")" "branches: [trunk]"
D="$(mk nogit)"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
has "not a git repo: main" "$(python3 "$GEN" "$D")" "branches: [main]"
D="$(mk detached)"; git init -q -b main "$D"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
git -C "$D" -c user.email=a@b -c user.name=n commit -q --allow-empty -m x
git -C "$D" checkout -q --detach
has "detached HEAD: main" "$(python3 "$GEN" "$D")" "branches: [main]"

echo "=== node: .nvmrc, no lockfile, pnpm ==="
D="$(mk nvmrc)"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"; echo "20" > "$D/.nvmrc"
OUT="$(python3 "$GEN" "$D")"
has "nvmrc: version file" "$OUT" "node-version-file: .nvmrc"
hasnt "nvmrc: no cache without a lockfile" "$OUT" "cache:"
D="$(mk pnpm)"
echo '{"scripts":{"test":"vitest run"}}' > "$D/package.json"; : > "$D/pnpm-lock.yaml"
OUT="$(python3 "$GEN" "$D")"
has "pnpm: corepack before setup-node" "$OUT" "corepack enable"
has "pnpm: frozen lockfile" "$OUT" "pnpm install --frozen-lockfile"
has "pnpm: cache" "$OUT" "cache: pnpm"

echo "=== python project ==="
D="$(mk py)"
mkdir "$D/tests"; echo 'def test_a(): pass' > "$D/tests/test_a.py"; echo "pytest" > "$D/requirements.txt"
OUT="$(python3 "$GEN" "$D")"; RC=$?
expect_eq "python: exit 0" "$RC" "0"
has "python: setup-python" "$OUT" "actions/setup-python@"
has "python: pip cache" "$OUT" "cache: pip"
has "python: requirements" "$OUT" "pip install -r requirements.txt"
has "python: pytest, as Gate 1 runs it" "$OUT" "python3 -m pytest -q"

echo "=== nothing detectable: nothing is generated ==="
D="$(mk empty)"
echo '{"name":"x","scripts":{"test":"echo \"Error: no test specified\" && exit 1"}}' > "$D/package.json"
OUT="$(python3 "$GEN" "$D" --write 2>"$WORK/err")"; RC=$?
expect_eq "none: exit 3" "$RC" "3"
expect_eq "none: no stdout" "$OUT" ""
[ ! -e "$D/.github" ] && ok "none: nothing written" || bad "none: nothing written"
has "none: says why" "$(cat "$WORK/err")" "no test command detected"

echo "=== existing workflows are untouched ==="
D="$(mk haswf)"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
mkdir -p "$D/.github/workflows"; echo "name: mine" > "$D/.github/workflows/ci.yml"
python3 "$GEN" "$D" --write 2>/dev/null; RC=$?
expect_eq "existing: exit 4" "$RC" "4"
expect_eq "existing: their workflow unchanged" "$(cat "$D/.github/workflows/ci.yml")" "name: mine"
[ ! -e "$D/.github/workflows/fulcrumaxe-ci.yml" ] && ok "existing: no generated file" || bad "existing: no generated file"
D="$(mk haswf2)"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
mkdir -p "$D/.github/workflows"; echo "name: mine" > "$D/.github/workflows/fulcrumaxe-ci.yml"
python3 "$GEN" "$D" --write 2>/dev/null
expect_eq "existing: a file of the same name is never overwritten" "$(cat "$D/.github/workflows/fulcrumaxe-ci.yml")" "name: mine"

echo "=== bootstrap: adds the file only when no workflows exist ==="
mkrepo() {
  local d; d="$(mk "$1")"
  git init -q -b main "$d"
  echo '{"name":"x","scripts":{"test":"node --test"}}' > "$d/package.json"
  echo "$d"
}
D="$(mkrepo boot)"
bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widgets "$D" >"$WORK/boot.log" 2>&1; RC=$?
expect_eq "bootstrap: exit 0" "$RC" "0"
[ -f "$D/.github/workflows/fulcrumaxe-ci.yml" ] && ok "bootstrap: workflow added" || bad "bootstrap: workflow added"
if grep -q "fulcrumaxe-ci.yml" "$D/.autonomous-team/engine-files.json"; then bad "bootstrap: workflow is not engine-owned"; else ok "bootstrap: workflow is not engine-owned"; fi
echo "# customer edit" >> "$D/.github/workflows/fulcrumaxe-ci.yml"
SUM="$(cksum < "$D/.github/workflows/fulcrumaxe-ci.yml")"
bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widgets "$D" >"$WORK/boot2.log" 2>&1; RC=$?
expect_eq "update: exit 0" "$RC" "0"
expect_eq "update: never rewrites the file" "$(cksum < "$D/.github/workflows/fulcrumaxe-ci.yml")" "$SUM"

D="$(mkrepo bootwf)"
mkdir -p "$D/.github/workflows"; echo "name: mine" > "$D/.github/workflows/ci.yml"
bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widgets "$D" >"$WORK/boot3.log" 2>&1; RC=$?
expect_eq "bootstrap with CI: exit 0" "$RC" "0"
[ ! -e "$D/.github/workflows/fulcrumaxe-ci.yml" ] && ok "bootstrap with CI: nothing added" || bad "bootstrap with CI: nothing added"
expect_eq "bootstrap with CI: their file unchanged" "$(cat "$D/.github/workflows/ci.yml")" "name: mine"

D="$(mkrepo bootdry)"
bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widgets --dry-run "$D" >"$WORK/boot4.log" 2>&1
[ ! -e "$D/.github" ] && ok "dry-run: writes nothing" || bad "dry-run: writes nothing"
has "dry-run: says it would add the workflow" "$(cat "$WORK/boot4.log")" "would write: $D/.github/workflows/fulcrumaxe-ci.yml"

D="$(mk bootnone)"; git init -q -b main "$D"; echo "# hi" > "$D/README.md"
bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widgets "$D" >"$WORK/boot5.log" 2>&1; RC=$?
expect_eq "bootstrap, nothing detectable: exit 0" "$RC" "0"
[ ! -e "$D/.github" ] && ok "bootstrap, nothing detectable: no workflow" || bad "bootstrap, nothing detectable: no workflow"

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
