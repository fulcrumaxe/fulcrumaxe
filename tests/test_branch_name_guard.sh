#!/usr/bin/env bash
# tests/test_branch_name_guard.sh — scripts/lib/branch-name-guard.sh: fx/ is
# reserved for the cloud's install; ordinary names pass. Real script, throwaway
# config files, nothing touches any repository.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
G="$SCRIPT_DIR/../scripts/lib/branch-name-guard.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }

echo '{}' > "$T/none.json"
echo '{"code_branch_prefix": "fx/"}' > "$T/fx.json"
echo '{"code_branch_prefix": "engine/"}' > "$T/other.json"

run() { # run <cfg> <args...>; sets RC and ERR
  local cfg="$1"; shift
  ERR="$(AUTONOMOUS_TEAM_CONFIG="$cfg" bash "$G" "$@" 2>&1 >/dev/null)"; RC=$?
}

for b in fx/url-detection fx/issue-19 fx/engine-update-0.4.1; do
  for cfg in none other; do
    run "$T/$cfg.json" check "$b"
    [[ $RC -eq 5 ]] && ok "$b refused (config $cfg)" || bad "$b not refused (config $cfg, rc=$RC)"
    run "$T/$cfg.json" check "$b" --plane code
    [[ $RC -eq 5 ]] && ok "$b refused on the code plane without an fx/ prefix (config $cfg)" || bad "$b allowed on code plane (config $cfg)"
  done
  run "$T/fx.json" check "$b"
  [[ $RC -eq 5 ]] && ok "$b refused on the discussion plane even with an fx/ prefix" || bad "$b allowed on discussion plane with fx/ prefix"
  run "$T/fx.json" check "$b" --plane code
  [[ $RC -eq 0 ]] && ok "$b allowed on the code plane when code_branch_prefix is fx/" || bad "$b refused on code plane with fx/ prefix (rc=$RC)"
done

run "$T/none.json" check fx/x
if echo "$ERR" | grep -q "reserved for the cloud's install" && echo "$ERR" | grep -q "engine/<name>"; then
  ok "message names the reserved prefix and the one to use instead"
else
  bad "message incomplete: $ERR"
fi

for b in url-detection engine/url-detection fx-docs xfx/a feature/fx/a FX/a; do
  run "$T/none.json" check "$b"
  [[ $RC -eq 0 ]] && ok "normal branch '$b' passes" || bad "normal branch '$b' refused (rc=$RC)"
done

run "$T/none.json" check; [[ $RC -eq 2 ]] && ok "no branch: usage error" || bad "no branch rc=$RC"
run "$T/none.json" check a --plane nope; [[ $RC -eq 2 ]] && ok "bad plane: usage error" || bad "bad plane rc=$RC"

echo "passed=$PASS failed=$FAIL"
[[ $FAIL -eq 0 ]]
