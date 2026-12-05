#!/usr/bin/env bash
# tests/test_fx_paths.sh -- shell-side twin of tests/test_fx_paths.py. Builds the
# shared fixture repos and checks BOTH scripts/lib/fx-paths.sh and
# fx_engine/fx_paths.py against the shared case table, so the halves provably agree.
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
    eng = fx_paths.engine_dir()
except fx_paths.FxPathsError:
    sys.stdout.buffer.write(b"ERR\n"); sys.exit(0)
try:
    lay = fx_paths.layout()
except fx_paths.FxPathsError:
    lay = None
root = fx_paths.project_root()
try:
    fx_paths.require_project_root(); req = ""
except fx_paths.FxPathsError:
    req = " REQ_ERR"
line = " ".join([str(lay) if lay else "-", root or "-", eng]) + req
sys.stdout.buffer.write(os.fsencode(line) + b"\n")'
SH_PROBE='source "$1" 2>/dev/null || { echo ERR; exit 0; }; fx_require_project_root 2>/dev/null && req="" || req=" REQ_ERR"; echo "${FX_LAYOUT:--} ${FX_PROJECT_ROOT:--} $FX_ENGINE_DIR$req"'

pass=0; fail=0
while IFS=$'\t' read -r name cwd envf lib expect; do
  [ -n "$name" ] || continue
  want="ERR"
  if [ "$expect" != "ERR" ]; then
    read -r l r e q <<<"$expect"
    r="${r//@SP/ }"; r="${r//@FF/$'\xff'}"; e="${e//@SP/ }"; e="${e//@FF/$'\xff'}"
    if [ "$r" = "-" ]; then r="-"; else r="$T/$r"; fi
    if [ "$e" = "@E" ]; then e="$ROOT"; else e="$T/$e"; fi
    want="$l $r $e${q:+ $q}"
  fi
  envargs=(-u FX_LAYOUT -u FX_PROJECT_ROOT -u FX_ENGINE_DIR "GIT_CEILING_DIRECTORIES=$T")
  if [ "$envf" != "-" ]; then
    read -r -a toks <<<"${envf//@D/$T}"
    envargs+=("${toks[@]}")
  fi
  cwd="${cwd//@SP/ }"; cwd="${cwd//@FF/$'\xff'}"
  case "$lib" in
    real) libp="$LIB"; pyp="$ROOT/fx_engine" ;;
    link) libp="$T/l2/tools/fx-paths.sh"; pyp="$T/l2/.fulcrumaxe/engine/fx_engine" ;;
    l2) libp="$T/l2/.fulcrumaxe/engine/scripts/lib/fx-paths.sh"; pyp="$T/l2/.fulcrumaxe/engine/fx_engine" ;;
    l2link) libp="$T/l2link_target/scripts/lib/fx-paths.sh"; pyp="$T/l2link_target/fx_engine" ;;
  esac
  sh_out="$(cd "$T/$cwd" && env "${envargs[@]}" bash -c "$SH_PROBE" x "$libp")"
  py_out="$(cd "$T/$cwd" && env "${envargs[@]}" python3 -I -c "$PY_PROBE" "$pyp")"
  if [ "$sh_out" = "$want" ] && [ "$py_out" = "$want" ]; then
    pass=$((pass+1))
  else
    fail=$((fail+1)); echo "FAIL $name: want [$want] shell [$sh_out] python [$py_out]"
  fi
done < "$HERE/fixtures/fx_paths_cases.tsv"

# FX_PATHS_LIB_DIR names the real directory even through a symlink.
got="$(cd "$T/l2/sub/deep" && env -u FX_LAYOUT "GIT_CEILING_DIRECTORIES=$T" bash -c 'source "$1"; echo "$FX_PATHS_LIB_DIR"' x "$T/l2/tools/fx-paths.sh")"
if [ "$got" = "$T/l2/.fulcrumaxe/engine/scripts/lib" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL lib dir via symlink: [$got]"; fi

# Failure leaves the caller's shell options alone and exports nothing.
got="$(cd "$T/l1" && env -u FX_LAYOUT "FX_ENGINE_DIR=$T/nope" "GIT_CEILING_DIRECTORIES=$T" bash -c 'b=$-; source "$1" 2>/dev/null; rc=$?; [ "$b" = "$-" ] && echo "same rc=$rc [${FX_LAYOUT-}]"' x "$LIB")"
if [ "$got" = "same rc=1 []" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL failure hygiene: [$got]"; fi

# fx_require_project_root: fails with the old message outside git, passes inside.
got="$(cd "$T/nogit" && env -u FX_PROJECT_ROOT -u FX_ENGINE_DIR -u FX_LAYOUT "GIT_CEILING_DIRECTORIES=$T" bash -c 'source "$1"; fx_require_project_root 2>&1; echo "rc=$? [${FX_PROJECT_ROOT-}]"' x "$LIB")"
want_msg="fx-paths: not inside a git repository and FX_PROJECT_ROOT is not set"
if [ "$got" = "$want_msg"$'\n'"rc=1 []" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL require outside git: [$got]"; fi
got="$(cd "$T/l1" && env -u FX_PROJECT_ROOT -u FX_ENGINE_DIR -u FX_LAYOUT "GIT_CEILING_DIRECTORIES=$T" bash -c 'source "$1"; fx_require_project_root; echo "rc=$?"' x "$LIB")"
if [ "$got" = "rc=0" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL require inside git: [$got]"; fi

echo "fx-paths shell test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
