#!/usr/bin/env bash
# tests/test_layout2_gate_roots.sh -- in a really installed layout 2, the pieces
# the gates rest on read the project, not the engine's own folder: two-repo
# mode, the tree a reviewer or the pipeline builds from a commit, and the files
# a spec is checked against.
#
# The engine is installed with the real bootstrap into a scratch git repository
# and every check runs from the installed location with no FX_* set. gh is a
# stand-in that fails.
set -uo pipefail
export FX_SKIP_MEMORY_SEED=1 BOOTSTRAP_SKIP_TEAMLOG=1

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
WORK="$(mktemp -d)"; WORK="$(readlink -f "$WORK")"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp" "$WORK/home"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" HOME="$WORK/home"
unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR AUTONOMOUS_TEAM_CONFIG \
  PR_TREE_PARENT VERIFY_TREE_PARENT AUTONOMOUS_TEAM_STATE_DIR

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

P="$WORK/project"; ENG="$P/.fulcrumaxe/engine"
git init -q "$P"
printf 'mine\n' > "$P/only-in-the-project.txt"
git -C "$P" add -A
git -C "$P" -c user.name=ci -c user.email=ci@example.invalid commit -q -m base
if ! bash "$REPO_ROOT/loop-bootstrap/bootstrap.sh" --repo acme/widget --layout 2 "$P" >"$WORK/boot.log" 2>&1; then
  tail -25 "$WORK/boot.log"; echo "FAIL: the layout 2 install did not run"; exit 1
fi
SHA="$(git -C "$P" rev-parse HEAD)"

# Two-repo mode is switched on in the project's own config.
python3 - "$P/.autonomous-team/config.json" <<'PY'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except FileNotFoundError:
    cfg = {}
cfg.update(repo="acme/widget", code_repo="acme/widget-code", code_default_branch="main")
json.dump(cfg, open(sys.argv[1], "w"))
PY
if (cd "$WORK" && bash -c 'source "$1/scripts/lib/two-repo-mode.sh" && two_repo_mode_active' _ "$ENG") >"$WORK/out" 2>&1; then
  ok "two-repo mode is read from the project's config"
else
  bad "two-repo mode is read from the project's config"; cat "$WORK/out"
fi

if (cd "$WORK" && bash -c 'source "$1/scripts/lib/verify-tree.sh" && verify_tree_build "$2" "$3"' _ "$ENG" "$SHA" "$WORK/verify") >"$WORK/out" 2>&1 \
   && [ -f "$WORK/verify/only-in-the-project.txt" ]; then
  ok "a verification tree is built from the project's commit"
else
  bad "a verification tree is built from the project's commit"; tail -8 "$WORK/out"
fi

got="$(cd "$WORK" && bash -c 'source "$1/scripts/lib/pr-tree.sh" 2>/dev/null; _prt_repo_root' _ "$ENG" 2>&1)"
if [ "$got" = "$P" ]; then ok "a pull request tree comes from the project"; else bad "a pull request tree comes from the project (got $got)"; fi

if (cd "$WORK" && PYTHONDONTWRITEBYTECODE=1 python3 - "$ENG/scripts/spec-acceptance-lint.py") >"$WORK/out" 2>&1 <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("lint", sys.argv[1])
lint = importlib.util.module_from_spec(spec)
sys.modules["lint"] = lint
spec.loader.exec_module(lint)
seen = []
lint._fetch_body = lambda number: "a body"
lint.lint = lambda body, root: seen.append(str(root)) or []
lint.main(["1"])
print(seen[0])
sys.exit(0 if seen[0] + "/.fulcrumaxe/engine/scripts/spec-acceptance-lint.py" == sys.argv[1] else 1)
PY
then
  ok "a spec is checked against the project's files"
else
  bad "a spec is checked against the project's files"; tail -8 "$WORK/out"
fi

echo ""
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
