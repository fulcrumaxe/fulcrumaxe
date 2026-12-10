#!/usr/bin/env bash
# tests/test_bootstrap_layout2.sh -- the installer writes layout 2 on a fresh
# repo and leaves a layout 1 install where it is. Real bootstrap runs into
# throwaway git repos; no network (gh is a stub that fails).
set -euo pipefail
export FX_SKIP_MEMORY_SEED=1  # real bootstrap runs must not seed the developer's own Claude memory

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BOOTSTRAP="$REPO_ROOT/loop-bootstrap/bootstrap.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" BOOTSTRAP_SKIP_TEAMLOG=1
unset LOOP_BOOTSTRAP_LAYOUT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }

new_repo() { # <dir>: a repo with files the engine must never touch
  mkdir -p "$1/scripts" "$1/.claude/agents"
  git -C "$1" init -q
  printf '# my project\n' > "$1/CLAUDE.md"
  printf 'echo mine\n' > "$1/scripts/deploy.sh"
  printf 'requests\n' > "$1/requirements.txt"
  printf -- '---\nname: executor\n---\nmine\n' > "$1/.claude/agents/executor.md"
  git -C "$1" add -A
  git -C "$1" -c user.name=t -c user.email=t@t commit -q -m base
}
install() { bash "$BOOTSTRAP" --repo acme/widget "$@" > "$WORK/last.log" 2>&1; }
# Everything but the install stamp's wall-clock field.
snapshot() { (cd "$1" && find . -path ./.git -prune -o -type f ! -name engine-install.json -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum); }

echo "--- fresh repo gets layout 2 ---"
L2="$WORK/l2"; new_repo "$L2"
install "$L2" && ok "bootstrap exits 0" || { bad "bootstrap exits 0"; cat "$WORK/last.log"; }
check "engine tree under .fulcrumaxe/engine" test -f "$L2/.fulcrumaxe/engine/fx_engine/server.py" -a -f "$L2/.fulcrumaxe/engine/scripts/start-the-day.sh" -a -f "$L2/.fulcrumaxe/engine/hooks/sandbox.py"
for p in fx_engine hooks templates; do
  check "nothing at the old root path $p/" test ! -e "$L2/$p"
done
check "user's scripts/ is only theirs" test "$(ls "$L2/scripts")" = "deploy.sh"
check "user's requirements.txt untouched" test "$(cat "$L2/requirements.txt")" = "requests"
check "no requirements-fulcrumaxe.txt" test ! -e "$L2/requirements-fulcrumaxe.txt"
check "engine's requirements live with the engine" test -s "$L2/.fulcrumaxe/engine/requirements.txt"
check "user's executor.md untouched" grep -qx mine "$L2/.claude/agents/executor.md"
check "engine agents are fx-*.md" test -f "$L2/.claude/agents/fx-executor.md"
check "engine commands are fx-*.md" test -f "$L2/.claude/commands/fx-start-the-day.md" -a ! -e "$L2/.claude/commands/start-the-day.md"
check "layout recorded as 2" python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1]))["layout"]==2 else 1)' "$L2/.autonomous-team/engine-install.json"
check "settings hooks name the engine dir" grep -q '.fulcrumaxe/engine/hooks/sandbox.py' "$L2/.claude/settings.json"
check "settings has no root hooks/ path" bash -c '! grep -q "CLAUDE_PROJECT_DIR/hooks/" "$1"' _ "$L2/.claude/settings.json"
check "CLAUDE.md keeps user text first" test "$(head -1 "$L2/CLAUDE.md")" = "# my project"
check "CLAUDE.md has the marked section" grep -qx '<!-- FULCRUMAXE:END -->' "$L2/CLAUDE.md"
check "CLAUDE.md section is short" test "$(wc -l < "$L2/CLAUDE.md")" -lt 30
check "full protocol is PROTOCOL.md" grep -q 'bash .fulcrumaxe/engine/scripts/start-the-day.sh' "$L2/.fulcrumaxe/engine/PROTOCOL.md"
check "PROTOCOL.md has no marker lines" bash -c '! grep -q LOOP_BOOTSTRAP_TEAM_LEAD "$1"' _ "$L2/.fulcrumaxe/engine/PROTOCOL.md"
check "manifest records engine-dir paths" grep -q '"path": ".fulcrumaxe/engine/scripts/start-the-day.sh"' "$L2/.autonomous-team/engine-files.json"
check "manifest records PROTOCOL.md" grep -q '"path": ".fulcrumaxe/engine/PROTOCOL.md"' "$L2/.autonomous-team/engine-files.json"

echo "--- fx-doctor looks at the layout 2 engine tree ---"
bash "$REPO_ROOT/scripts/fx-doctor.sh" collisions --engine-root "$REPO_ROOT" --repo-root "$L2" --repo acme/widget > "$WORK/doc.log" 2>&1 || true
check "doctor: clean layout 2 install has no links" grep -q '^links .*: none' "$WORK/doc.log"
ln -s /etc/hostname "$L2/.fulcrumaxe/engine/planted-link"
bash "$REPO_ROOT/scripts/fx-doctor.sh" collisions --engine-root "$REPO_ROOT" --repo-root "$L2" --repo acme/widget > "$WORK/doc.log" 2>&1 || true
check "doctor: a link under .fulcrumaxe/engine is reported" grep -q 'fulcrumaxe/engine/planted-link' "$WORK/doc.log"
rm -f "$L2/.fulcrumaxe/engine/planted-link"

echo "--- a second run changes nothing ---"
before="$(snapshot "$L2")"
install "$L2" && ok "rerun exits 0" || { bad "rerun exits 0"; cat "$WORK/last.log"; }
check "rerun leaves every file as it was" test "$(snapshot "$L2")" = "$before"
check "--layout 1 does not move a layout 2 install" bash -c '! bash "$1" --repo acme/widget --layout 1 "$2" >/dev/null 2>&1' _ "$BOOTSTRAP" "$L2"
check "...and left it untouched" test "$(snapshot "$L2")" = "$before"

echo "--- dry run writes nothing ---"
DR="$WORK/dry"; new_repo "$DR"; before_dr="$(snapshot "$DR")"
bash "$BOOTSTRAP" --repo acme/widget --dry-run "$DR" > "$WORK/dry.log" 2>&1 && ok "dry run exits 0" || { bad "dry run exits 0"; cat "$WORK/dry.log"; }
check "dry run wrote nothing" test "$(snapshot "$DR")" = "$before_dr" -a ! -e "$DR/.fulcrumaxe"

echo "--- a layout 1 install is left alone ---"
L1="$WORK/l1"; new_repo "$L1"
install --layout 1 "$L1" && ok "layout 1 install exits 0" || { bad "layout 1 install exits 0"; cat "$WORK/last.log"; }
check "layout 1 engine at the root" test -f "$L1/fx_engine/server.py" -a ! -e "$L1/.fulcrumaxe"
check "layout 1 stamp has no layout key" python3 -c 'import json,sys; sys.exit(0 if "layout" not in json.load(open(sys.argv[1])) else 1)' "$L1/.autonomous-team/engine-install.json"
before1="$(snapshot "$L1")"
install "$L1" && ok "default run on layout 1 exits 0" || { bad "default run on layout 1 exits 0"; cat "$WORK/last.log"; }
check "layout 1 install unchanged by the default run" test "$(snapshot "$L1")" = "$before1"
check "no .fulcrumaxe appeared" test ! -e "$L1/.fulcrumaxe"

echo "--- a pre-stamp layout 1 install (marker only) stays layout 1 ---"
LM="$WORK/lm"; new_repo "$LM"
printf '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->\nold\n<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->\n' >> "$LM/CLAUDE.md"
install --adopt "$LM" && ok "marker-only repo exits 0" || { bad "marker-only repo exits 0"; cat "$WORK/last.log"; }
check "marker-only repo got layout 1" test -f "$LM/fx_engine/server.py" -a ! -e "$LM/.fulcrumaxe"

echo "--- a layout 1 install that lost its stamp never gets a second engine ---"
for variant in marker-removed claude-md-missing; do
  LS="$WORK/ls-$variant"; new_repo "$LS"
  install --layout 1 "$LS" || { bad "$variant: setup install"; cat "$WORK/last.log"; }
  rm -f "$LS/.autonomous-team/engine-install.json"
  if [[ "$variant" == marker-removed ]]; then
    python3 - "$LS/CLAUDE.md" <<'PY'
import re, sys
t = open(sys.argv[1]).read()
t = re.sub(r"<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->.*?<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->\n?", "", t, flags=re.S)
open(sys.argv[1], "w").write(t)
PY
    check "$variant: marker really gone" bash -c '! grep -q LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START "$1"' _ "$LS/CLAUDE.md"
  else
    rm -f "$LS/CLAUDE.md"
  fi
  # Either layout 1 (exit 0) or a refusal is acceptable; a second copy never.
  install "$LS" || true
  check "$variant: no .fulcrumaxe/engine created" test ! -e "$LS/.fulcrumaxe"
  check "$variant: exactly one engine copy at the root" test -f "$LS/fx_engine/server.py"
  # A request for layout 2 must be refused, not honoured.
  check "$variant: --layout 2 refused" bash -c '! bash "$1" --repo acme/widget --layout 2 "$2" >/dev/null 2>&1' _ "$BOOTSTRAP" "$LS"
  check "$variant: still no .fulcrumaxe after --layout 2" test ! -e "$LS/.fulcrumaxe"
done

echo "--- inconsistent engine files without a stamp: refuse ---"
AM="$WORK/amb"; new_repo "$AM"
printf '#!/bin/sh\n' > "$AM/scripts/start-the-day.sh"
before_am="$(snapshot "$AM")"
check "lone scripts/start-the-day.sh refuses" bash -c '! bash "$1" --repo acme/widget "$2" >/dev/null 2>&1' _ "$BOOTSTRAP" "$AM"
check "...and wrote nothing" test "$(snapshot "$AM")" = "$before_am" -a ! -e "$AM/.fulcrumaxe"

echo ""
echo "layout 2 installer: $PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
