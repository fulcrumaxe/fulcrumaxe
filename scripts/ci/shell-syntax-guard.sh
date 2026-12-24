#!/usr/bin/env bash
# Every shell script in the repository must parse (bash -n, nothing is run).
# A script that does not parse stops everything that sources it, and a test
# suite that never sources it stays green. One bash per file: `bash -n a b`
# checks only a.
#
# Usage: bash scripts/ci/shell-syntax-guard.sh [ROOT]
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"

checked=0 failed=0
while IFS= read -r -d '' file; do
  [[ -f "$ROOT/$file" ]] || continue
  checked=$((checked + 1))
  if ! out="$(bash -n "$ROOT/$file" 2>&1)"; then
    failed=$((failed + 1))
    printf 'FAIL: %s does not parse\n%s\n' "$file" "$out"
  fi
done < <(git -C "$ROOT" ls-files -z -- '*.sh')

if [[ "$checked" -eq 0 ]]; then
  echo "FAIL: found no shell script under $ROOT"
  exit 1
fi
echo "shell-syntax-guard: $checked script(s), $failed do(es) not parse"
[[ "$failed" -eq 0 ]]
