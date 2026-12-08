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

if echo "$OUT1" | grep -q '\[ASK\] Gates not true: phased_orchestration docs_writer'; then ok "off gates are reported as an ask"
else bad "gate ask missing" "$OUT1"; fi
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

# Installer default (coldstart/operator) still targets the tracked file.
P2="$T/proj2"; mkdir -p "$P2/scripts" "$P2/hooks" "$P2/.claude"
cp "$REPO_ROOT/scripts/install-sandbox-hook.sh" "$P2/scripts/"; cp "$REPO_ROOT"/hooks/*.py "$P2/hooks/"
(cd "$P2" && HOME="$T/home" bash scripts/install-sandbox-hook.sh >/dev/null 2>&1)
if grep -q 'sandbox.py' "$P2/.claude/settings.json" && [[ ! -e "$P2/.claude/settings.local.json" ]]; then ok "default install still writes tracked settings.json"
else bad "default install target changed"; fi

echo "=== Results: $PASS passed, $FAIL failed ==="
[[ "$FAIL" -eq 0 ]]
