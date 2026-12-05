#!/usr/bin/env bash
# tests/test_fx_paths.sh -- shell-side twin of tests/test_fx_paths.py. Builds the
# shared fixture repos and checks BOTH scripts/lib/fx-paths.sh and
# backend/fx_paths.py against the shared case table, so the halves provably agree.
# Run: bash tests/test_fx_paths.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$HERE/.." && pwd -P)"
LIB="$ROOT/scripts/lib/fx-paths.sh"
T="$(mktemp -d)"; T="$(readlink -f "$T")"
trap 'rm -rf "$T"' EXIT
bash "$HERE/fixtures/fx_paths_fixtures.sh" "$T" || { echo "fixture build failed"; exit 1; }

PY_PROBE='import os, sys; sys.path.insert(0, sys.argv[1]); import fx_paths
try:
    line = " ".join([str(fx_paths.layout()), fx_paths.project_root(), fx_paths.engine_dir()])
except fx_paths.FxPathsError:
    line = "ERR"
sys.stdout.buffer.write(os.fsencode(line) + b"\n")'
SH_PROBE='source "$1" 2>/dev/null || { echo ERR; exit 0; }; echo "$FX_LAYOUT $FX_PROJECT_ROOT $FX_ENGINE_DIR"'

pass=0; fail=0
while IFS=$'\t' read -r name cwd envf lib expect; do
  [ -n "$name" ] || continue
  want="ERR"
  if [ "$expect" != "ERR" ]; then
    read -r l r e <<<"$expect"
    r="${r//@SP/ }"; r="${r//@FF/$'\xff'}"; e="${e//@SP/ }"; e="${e//@FF/$'\xff'}"
    want="$l $T/$r $T/$e"
  fi
  envargs=(-u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR "GIT_CEILING_DIRECTORIES=$T")
  if [ "$envf" != "-" ]; then
    read -r -a toks <<<"${envf//@D/$T}"
    envargs+=("${toks[@]}")
  fi
  cwd="${cwd//@SP/ }"; cwd="${cwd//@FF/$'\xff'}"
  libp="$LIB"; [ "$lib" = link ] && libp="$T/l2/tools/fx-paths.sh"
  sh_out="$(cd "$T/$cwd" && env "${envargs[@]}" bash -c "$SH_PROBE" x "$libp")"
  py_out="$(cd "$T/$cwd" && env "${envargs[@]}" python3 -I -c "$PY_PROBE" "$ROOT/backend")"
  if [ "$sh_out" = "$want" ] && [ "$py_out" = "$want" ]; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL $name: want [$want] shell [$sh_out] python [$py_out]"
  fi
done < "$HERE/fixtures/fx_paths_cases.tsv"

# FX_PATHS_LIB_DIR names the real directory even through a symlink.
got="$(cd "$T/l2/sub/deep" && env -u FX_LAYOUT "GIT_CEILING_DIRECTORIES=$T" bash -c 'source "$1"; echo "$FX_PATHS_LIB_DIR"' x "$T/l2/tools/fx-paths.sh")"
if [ "$got" = "$ROOT/scripts/lib" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lib dir via symlink: [$got]"; fi

# Failure leaves the caller's shell options alone and exports nothing.
got="$(cd "$T/l2miss" && env -u FX_LAYOUT "GIT_CEILING_DIRECTORIES=$T" bash -c 'b=$-; source "$1" 2>/dev/null; rc=$?; [ "$b" = "$-" ] && echo "same rc=$rc [${FX_LAYOUT-}]"' x "$LIB")"
if [ "$got" = "same rc=1 []" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL failure hygiene: [$got]"; fi

echo "fx-paths shell test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
