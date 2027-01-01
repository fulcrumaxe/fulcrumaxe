#!/usr/bin/env bash
# tests/test_selfheal_leaves_tracked_config_clean.sh
#
# B30: start-the-day's self-heal used to edit the tracked .claude/settings.json
# (sandbox hook install) and the tracked .autonomous-team/config.json (gate
# flips) in the live working copy. The edit stayed uncommitted, the next
# morning's divergence check (repo_divergence.py) halted the ritual, and a
# later pull could conflict. This test runs the real self-heal steps 2 and 3,
# lifted verbatim out of scripts/start-the-day.sh, inside a throwaway repo and
# asserts:
#   - git status shows no change to either tracked file,
#   - the sandbox hook still got registered (in gitignored settings.local.json),
#   - gates that are not true are reported, not rewritten,
#   - the divergence check is quiet, and a second run changes nothing.
#
# Self-contained: everything lives under mktemp -d with HOME pointed there.
# Usage: bash tests/test_selfheal_leaves_tracked_config_clean.sh

set -uo pipefail
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()   { echo "PASS: $1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL: $1"; [[ -n "${2:-}" ]] && echo "      $2"; FAIL=$((FAIL + 1)); }

P="$T/proj"
mkdir -p "$P/scripts" "$P/hooks" "$P/fx_engine" "$P/.claude" "$P/.autonomous-team" "$T/home"
cp "$REPO_ROOT/scripts/install-sandbox-hook.sh" "$REPO_ROOT/scripts/audit-registered-hooks.sh" "$P/scripts/"
mkdir -p "$P/scripts/lib"; cp "$REPO_ROOT/scripts/lib/project-root.sh" "$(dirname "$REPO_ROOT/scripts/lib/project-root.sh")/fx-paths.sh" "$REPO_ROOT/scripts/lib/selfheal-dial.sh" "$P/scripts/lib/"
cp "$REPO_ROOT"/hooks/*.py "$P/hooks/"
cp "$REPO_ROOT"/fx_engine/*.py "$P/fx_engine/"
cp "$REPO_ROOT/.gitignore" "$P/.gitignore"
echo '{}' > "$P/.claude/settings.json"
cat > "$P/.autonomous-team/config.json" <<'JSON'
{"gates": {"phased_orchestration": false, "phased_code_review": true,
 "live_run_analyst": true, "release_manager": true, "docs_writer": false}}
JSON
git -C "$P" init -q -b main
git -C "$P" add -A >/dev/null 2>&1
git -C "$P" -c user.email=t@t -c user.name=t commit -q -m base

# Lift self-heal steps 2 (sandbox hook) and 3 (gates) out of the real script.
BLOCK="$T/block.sh"
{
  echo 'SELFHEAL_WARNS=()'
  echo 'REPO_ROOT="$PWD"'   # the engine tree; here the fixture itself
  echo 'SCRIPT_DIR="$PWD/scripts"; OWN_ROOT="$PWD"'
  sed -n '/^# 2\. Sandbox hook/,/^# 4\. Dashboard ports/p' "$REPO_ROOT/scripts/start-the-day.sh" | sed '$d'
  echo 'printf "WARNS:%s\n" "${#SELFHEAL_WARNS[@]}"'
} > "$BLOCK"
[[ "$(wc -l < "$BLOCK")" -gt 20 ]] || bad "extracted self-heal block" "block too short; markers moved?"

run_block() { (cd "$P" && HOME="$T/home" bash "$BLOCK" 2>&1); }

OUT1="$(run_block)"
TRACKED_STATUS="$(git -C "$P" status --porcelain -- .claude/settings.json .autonomous-team/config.json)"
if [[ -z "$TRACKED_STATUS" ]]; then ok "self-heal leaves tracked settings.json and config.json unmodified"
else bad "tracked config modified" "$TRACKED_STATUS"; fi

if grep -q 'sandbox.py' "$P/.claude/settings.local.json" 2>/dev/null; then ok "sandbox hook registered in settings.local.json"
else bad "sandbox hook not registered locally" "$OUT1"; fi

if echo "$OUT1" | grep -q 'Sandbox hook installed' ; then ok "run 1 reported the install"; else bad "run 1 install message" "$OUT1"; fi

if git -C "$P" status --porcelain | grep -q 'settings.local.json'; then bad "settings.local.json is not gitignored"
else ok "settings.local.json is gitignored (no untracked noise)"; fi

if echo "$OUT1" | grep -q '\[INFO\] gates.phased_orchestration is off'; then ok "off gates are reported as info"
else bad "gate info missing" "$OUT1"; fi
if grep -q '"phased_orchestration": false' "$P/.autonomous-team/config.json"; then ok "gate value not rewritten"
else bad "gate value was rewritten"; fi

DIV="$(cd "$P" && python3 fx_engine/repo_divergence.py check --repo-root "$P" 2>&1)"; DIV_RC=$?
if [[ $DIV_RC -eq 0 ]]; then ok "divergence check stays quiet after self-heal"
else bad "divergence check fired (rc=$DIV_RC)" "$DIV"; fi

SNAP1="$(cd "$P" && sha256sum .claude/settings.json .claude/settings.local.json .autonomous-team/config.json)"
OUT2="$(run_block)"
SNAP2="$(cd "$P" && sha256sum .claude/settings.json .claude/settings.local.json .autonomous-team/config.json)"
if [[ "$SNAP1" == "$SNAP2" ]]; then ok "second run changes nothing"; else bad "second run changed files" "$OUT2"; fi
if echo "$OUT2" | grep -q 'Sandbox hook entry present and resolves in-repo'; then ok "second run sees the local registration (no reinstall)"
else bad "second run did not see local registration" "$OUT2"; fi


# ── Fence regression: another in-repo hook must not read as "sandbox present" ──
reset_proj() {  # $1=dir; fresh repo with an EMPTY tracked settings file
  local d="$1"
  rm -rf "$d"; mkdir -p "$d/scripts" "$d/hooks" "$d/fx_engine" "$d/.claude" "$d/.autonomous-team"
  cp "$REPO_ROOT/scripts/install-sandbox-hook.sh" "$REPO_ROOT/scripts/audit-registered-hooks.sh" "$d/scripts/"
  mkdir -p "$d/scripts/lib"; cp "$REPO_ROOT/scripts/lib/project-root.sh" "$(dirname "$REPO_ROOT/scripts/lib/project-root.sh")/fx-paths.sh" "$REPO_ROOT/scripts/lib/selfheal-dial.sh" "$d/scripts/lib/"
  cp "$REPO_ROOT"/hooks/*.py "$d/hooks/"; cp "$REPO_ROOT"/fx_engine/*.py "$d/fx_engine/"
  cp "$REPO_ROOT/.gitignore" "$d/.gitignore"
  echo '{}' > "$d/.claude/settings.json"; echo '{}' > "$d/.autonomous-team/config.json"
  git -C "$d" init -q -b main; git -C "$d" add -A >/dev/null 2>&1
  git -C "$d" -c user.email=t@t -c user.name=t commit -q -m base
}
run_in() { (cd "$1" && HOME="$T/home" bash "$BLOCK" 2>&1); }

P3="$T/proj3"; reset_proj "$P3"
cp "$REPO_ROOT/scripts/install-enforcement-hooks.sh" "$P3/scripts/"
(cd "$P3" && HOME="$T/home" bash scripts/install-enforcement-hooks.sh >/dev/null 2>&1)
OUT3="$(run_in "$P3")"
if echo "$OUT3" | grep -q 'Sandbox hook installed' && python3 - "$P3/.claude/settings.local.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
have = {e["matcher"] for e in s["hooks"]["PreToolUse"] for h in e["hooks"] if h["command"] == 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'}
sys.exit(0 if {"Agent", "Bash", "Edit", "Write", "NotebookEdit", "EnterWorktree"} <= have else 1)
PY
then ok "empty tracked file plus enforcement hooks: sandbox hook is installed for all six tools"
else bad "enforcement hooks masked a missing sandbox hook" "$OUT3"; fi
if [[ -z "$(git -C "$P3" status --porcelain -- .claude/settings.json)" ]]; then ok "...and the tracked settings.json is still unmodified"
else bad "tracked settings.json modified in enforcement case"; fi

P4="$T/proj4"; reset_proj "$P4"
cat > "$P4/.claude/settings.local.json" <<'JSON'
{"hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "python3 $CLAUDE_PROJECT_DIR/hooks/not_there.py"}]}]}}
JSON
OUT4="$(run_in "$P4")"
if echo "$OUT4" | grep -q 'Sandbox hook installed' && grep -q 'hooks/sandbox.py' "$P4/.claude/settings.local.json"; then
  ok "a local entry pointing at a missing script leads to a reinstall"
else bad "missing-script entry did not trigger reinstall" "$OUT4"; fi

P5="$T/proj5"; reset_proj "$P5"
python3 - "$P5/.claude/settings.json" <<'PY'
import json, sys
json.dump({"hooks": {"PreToolUse": [{"matcher": m, "hooks": [{"type": "command", "command": "python3 $CLAUDE_PROJECT_DIR/hooks/sandbox.py"}]} for m in ("Agent", "Bash", "Edit", "Write", "NotebookEdit", "EnterWorktree")]}}, open(sys.argv[1], "w"))
PY
OUT5="$(run_in "$P5")"
if echo "$OUT5" | grep -q 'Sandbox hook entry present' && [[ ! -e "$P5/.claude/settings.local.json" ]]; then ok "fully registered tracked file: nothing installed, no overlay created"
else bad "complete registration was touched" "$OUT5"; fi

# ── Gates: a default config gives no gate warning ──
P6="$T/proj6"; reset_proj "$P6"
OUT6="$(run_in "$P6")"
if echo "$OUT6" | grep -qE '\[ASK\] gates\.|has unexpected value'; then bad "default config produced a gate warning" "$OUT6"
else ok "default config: no gate warning"; fi
if echo "$OUT6" | grep -q '\[INFO\] gates.phased_orchestration is off (default off)'; then ok "default-off gate is an info line"
else bad "default-off info line missing" "$OUT6"; fi
if echo "$OUT1" | grep -q '\[INFO\] gates.docs_writer is off (committed false)'; then ok "committed-false gate is an info line, not a warning"
else bad "committed-false info line missing" "$OUT1"; fi
P7="$T/proj7"; reset_proj "$P7"
echo '{"gates": {"docs_writer": "maybe"}}' > "$P7/.autonomous-team/config.json"
OUT7="$(run_in "$P7")"
if echo "$OUT7" | grep -q '\[ASK\] gates.docs_writer has unexpected value'; then ok "a non-boolean gate value is still a warning"
else bad "unexpected gate value not flagged" "$OUT7"; fi

# ── disableAllHooks surfaces in the ritual ──
P8="$T/proj8"; reset_proj "$P8"
echo '{"disableAllHooks": true}' > "$P8/.claude/settings.local.json"
OUT8="$(run_in "$P8")"
if echo "$OUT8" | grep -q '\[WARN\] disableAllHooks is true'; then ok "ritual warns when disableAllHooks is true"
else bad "disableAllHooks not surfaced" "$OUT8"; fi

# ── Round 3: registrations that never run the sandbox do not suppress the install ──
for NAME in regex echo ortrue; do
  MATCHER=""; CMD=""
  case "$NAME" in
    regex) MATCHER='Agent|Bash|Edit|Write|NotebookEdit|EnterWorktree|['; CMD='python3 $CLAUDE_PROJECT_DIR/hooks/sandbox.py' ;;
    echo) MATCHER='Agent|Bash|Edit|Write|NotebookEdit|EnterWorktree'; CMD='echo $CLAUDE_PROJECT_DIR/hooks/sandbox.py' ;;
    ortrue) MATCHER='Agent|Bash|Edit|Write|NotebookEdit|EnterWorktree'; CMD='python3 $CLAUDE_PROJECT_DIR/hooks/sandbox.py || true' ;;
  esac
  PX="$T/proj_r3_$NAME"; reset_proj "$PX"
  python3 - "$PX/.claude/settings.json" "$MATCHER" "$CMD" <<'PY'
import json, sys
f, m, c = sys.argv[1:]
json.dump({"hooks": {"PreToolUse": [{"matcher": m, "hooks": [{"type": "command", "command": c}]}]}}, open(f, "w"))
PY
  git -C "$PX" add -A >/dev/null 2>&1; git -C "$PX" -c user.email=t@t -c user.name=t commit -q -m reg
  OUTX="$(run_in "$PX")"
  if echo "$OUTX" | grep -q 'Sandbox hook installed' && python3 - "$PX/.claude/settings.local.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
have = {e["matcher"] for e in s["hooks"]["PreToolUse"] for h in e["hooks"] if h["command"] == 'python3 "$CLAUDE_PROJECT_DIR/hooks/sandbox.py"'}
sys.exit(0 if {"Agent", "Bash", "Edit", "Write", "NotebookEdit", "EnterWorktree"} <= have else 1)
PY
  then ok "tracked '$NAME' registration never runs the sandbox: it is installed locally"
  else bad "tracked '$NAME' registration suppressed the install" "$OUTX"; fi
done

# A comma list in the tracked file is a real registration: nothing is duplicated.
PC="$T/proj_r3_comma"; reset_proj "$PC"
python3 - "$PC/.claude/settings.json" <<'PY'
import json, sys
json.dump({"hooks": {"PreToolUse": [{"matcher": "Agent, Bash,Edit | Write,NotebookEdit,EnterWorktree", "hooks": [{"type": "command", "command": "python3 $CLAUDE_PROJECT_DIR/hooks/sandbox.py"}]}]}}, open(sys.argv[1], "w"))
PY
OUTC="$(run_in "$PC")"
if echo "$OUTC" | grep -q 'Sandbox hook entry present' && [[ ! -e "$PC/.claude/settings.local.json" ]]; then ok "a comma list in the tracked file counts: nothing installed"
else bad "comma list was not honoured" "$OUTC"; fi

# The install only gets an [OK] when a re-audit says REGISTERED.
PA="$T/proj_r3_noscript"; reset_proj "$PA"
rm -f "$PA/hooks/sandbox.py"
OUTA="$(run_in "$PA")"
if echo "$OUTA" | grep -q '\[OK\] Sandbox hook installed'; then bad "installer success claimed with no sandbox script" "$OUTA"
else ok "no [OK] installed line when the sandbox script is absent"; fi

# ── Round 3: a gate reader crash and a corrupt config.json are yellow ──
PG="$T/proj_r3_gatecrash"; reset_proj "$PG"
echo 'raise ImportError("b30x unimportable")' > "$PG/fx_engine/control_plane.py"
OUTG="$(run_in "$PG")"
if echo "$OUTG" | grep -q '\[WARN\] gate reader failed' && ! echo "$OUTG" | grep -q 'Gate values correct' && echo "$OUTG" | grep -q 'WARNS:[1-9]'; then ok "an unimportable control_plane is a [WARN] and yellow, not 'values correct'"
else bad "gate reader crash was silent" "$OUTG"; fi

PJ="$T/proj_r3_badjson"; reset_proj "$PJ"
echo '{ this is not json' > "$PJ/.autonomous-team/config.json"
OUTJ="$(run_in "$PJ")"
if echo "$OUTJ" | grep -q '\[WARN\] .autonomous-team/config.json is not valid JSON' && echo "$OUTJ" | grep -q 'WARNS:[1-9]'; then ok "a config.json that is not valid JSON is a [WARN] and yellow"
else bad "corrupt config.json read as defaults" "$OUTJ"; fi
if echo "$OUTJ" | grep -q 'Gate values correct'; then bad "corrupt config.json still said values correct"; else ok "corrupt config.json never says gate values are correct"; fi

# Installer default (coldstart/operator) still targets the tracked file.
P2="$T/proj2"; mkdir -p "$P2/scripts" "$P2/hooks" "$P2/.claude"
cp "$REPO_ROOT/scripts/install-sandbox-hook.sh" "$P2/scripts/"; cp "$REPO_ROOT"/hooks/*.py "$P2/hooks/"
mkdir -p "$P2/scripts/lib"; cp "$REPO_ROOT/scripts/lib/project-root.sh" "$(dirname "$REPO_ROOT/scripts/lib/project-root.sh")/fx-paths.sh" "$P2/scripts/lib/"
(cd "$P2" && HOME="$T/home" bash scripts/install-sandbox-hook.sh >/dev/null 2>&1)
if grep -q 'sandbox.py' "$P2/.claude/settings.json" && [[ ! -e "$P2/.claude/settings.local.json" ]]; then ok "default install still writes tracked settings.json"
else bad "default install target changed"; fi

echo "=== Results: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
