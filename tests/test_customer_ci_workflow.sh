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
hasnt "node: no branch filter, so every base branch is covered" "$OUT" "branches:"
has "node: pull_request types" "$OUT" "types: [opened, synchronize, reopened, edited]"
has "node: job if: retarget runs, title edit does not" "$OUT" "if: github.event.action != 'edited' || github.event.changes.base != null"
has "node: a no-op edit gets its own concurrency group" "$OUT" "&& 'noop' || 'run' }}"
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
OUT="$(python3 "$GEN" "$D" --timeout-minutes 25)"
has "node: timeout override" "$OUT" "timeout-minutes: 25"
python3 "$GEN" "$D" --default-branch main >/dev/null 2>&1; expect_eq "node: no default-branch option any more" "$?" "2"

echo "=== every base branch: the same YAML for default, non-default and stacked PRs ==="
D="$(mk bases)"
echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
for B in master trunk; do
  git init -q -b "$B" "$D/r$B" 2>/dev/null; cp "$D/package.json" "$D/r$B/"
done
A="$(python3 "$GEN" "$D/rmaster")"; B2="$(python3 "$GEN" "$D/rtrunk")"
expect_eq "YAML does not depend on the repo's default branch" "$A" "$B2"
hasnt "no branches filter at all (a PR into another PR's branch still runs)" "$A" "branches"
# Mirror of the job's `if:` over the events GitHub delivers.
python3 - "$A" <<'PY' && ok "if: opened/synchronize/reopened run; retarget runs; title/body edit does not" || bad "if: expression table"
import sys
text = sys.argv[1]
expr = "github.event.action != 'edited' || github.event.changes.base != null"
assert ("if: " + expr) in text
def job_runs(action, changes):
    return action != "edited" or changes.get("base") is not None
cases = [("opened", {}, True), ("synchronize", {}, True), ("reopened", {}, True),
         ("edited", {"base": {"ref": {"from": "main"}}}, True),   # retarget
         ("edited", {"title": {"from": "x"}}, False),             # title-only
         ("edited", {"body": {"from": "x"}}, False)]              # body-only
for action, changes, want in cases:
    assert job_runs(action, changes) == want, (action, changes)
PY

echo "=== nothing outside printable ASCII reaches the YAML ==="
inject() {  # inject <name> <char-escape>
  local d; d="$(mk "inj-$1")"
  python3 - "$d" "$2" <<'PY'
import json, os, sys
d, ch = sys.argv[1], sys.argv[2].encode().decode("unicode_escape")
os.makedirs(d + "/.autonomous-team", exist_ok=True)
json.dump({"tests": {"command": ["npm", "test" + ch + "permissions: write-all"]}},
          open(d + "/.autonomous-team/config.json", "w"))
PY
  OUT="$(python3 "$GEN" "$d" 2>"$WORK/err")"; RC=$?
  expect_eq "$1: refused (exit 2)" "$RC" "2"
  expect_eq "$1: nothing printed" "$OUT" ""
  hasnt "$1: no permissions: write-all anywhere" "$OUT" "write-all"
}
inject "U+2028 line separator" ' '
inject "U+2029 paragraph separator" ' '
inject "U+0085 next line" '\u0085'
inject "newline" '\n'
inject "U+200B zero-width space (Cf)" '​'
D="$(mk injinstall)"
python3 - "$D" <<'PY'
import json, os, sys
d = sys.argv[1]
os.makedirs(d + "/.autonomous-team", exist_ok=True)
json.dump({"tests": {"command": ["npm", "test"], "install": ["npm", "ci permissions: write-all"]}},
          open(d + "/.autonomous-team/config.json", "w"))
PY
python3 "$GEN" "$D" >/dev/null 2>&1; expect_eq "install argv with U+2028: refused" "$?" "2"
D="$(mk injnode)"
python3 - "$D" <<'PY'
import json
d = __import__("sys").argv[1]
json.dump({"engines": {"node": ">=18 permissions: write-all"}, "scripts": {"test": "node t.js"}},
          open(d + "/package.json", "w"))
PY
OUT="$(python3 "$GEN" "$D")"
hasnt "engines.node with U+2028: not interpolated" "$OUT" "write-all"
has "engines.node with U+2028: falls back to LTS" "$OUT" "node-version: 'lts/*'"
D="$(mk injnodenl)"
printf '{"engines":{"node":">=18\\n"},"scripts":{"test":"node t.js"}}' > "$D/package.json"
has "engines.node trailing newline is stripped, not carried" "$(python3 "$GEN" "$D")" "node-version: '>=18'"
D="$(mk injascii)"
python3 - "$D" <<'PY'
import json
d = __import__("sys").argv[1]
json.dump({"scripts": {"test": "node t.js"}, "engines": {"node": "${{ secrets.X }}"}}, open(d + "/package.json", "w"))
PY
hasnt "an expression in engines.node is not interpolated" "$(python3 "$GEN" "$D")" "secrets"
if python3 -c 'import yaml' 2>/dev/null; then
  D="$(mk yamlcheck)"; echo '{"scripts":{"test":"node t.js"}}' > "$D/package.json"
  python3 "$GEN" "$D" | python3 -c 'import sys,yaml; d=yaml.safe_load(sys.stdin); assert list(d["permissions"])==["contents"] and d["permissions"]["contents"]=="read"' \
    && ok "parsed YAML: only contents: read" || bad "parsed YAML: only contents: read"
fi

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
