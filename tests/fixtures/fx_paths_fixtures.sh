#!/usr/bin/env bash
# Builds the fixture repos shared by tests/test_fx_paths.py and
# tests/test_fx_paths.sh, so the Python and shell halves are tested against the
# very same trees. Usage: bash fx_paths_fixtures.sh <empty-dir>
set -euo pipefail
D="$1"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SRC="$(cd "$HERE/../.." && pwd -P)"

copy_engine() {  # dir: a minimal engine tree holding the two libraries
  mkdir -p "$1/scripts/lib" "$1/fx_engine"
  cp "$SRC/scripts/lib/fx-paths.sh" "$1/scripts/lib/"
  cp "$SRC/fx_engine/fx_paths.py" "$1/fx_engine/"
}

mkrepo() {  # name [install-json-content]
  mkdir -p "$D/$1/sub/deep"
  git -C "$D/$1" init -q
  if [ "$#" -ge 2 ]; then
    mkdir -p "$D/$1/.autonomous-team"
    printf '%s' "$2" > "$D/$1/.autonomous-team/engine-install.json"
  fi
}

mkrepo l1
mkrepo l1x '{"layout": 1}'
mkrepo nokey '{"engine_version": "0.4.0"}'
mkrepo l2 '{"layout": 2}'
mkdir -p "$D/l2/.fulcrumaxe/engine" "$D/l2/tools"
copy_engine "$D/l2/.fulcrumaxe/engine"
ln -s ../.fulcrumaxe/engine/scripts/lib/fx-paths.sh "$D/l2/tools/fx-paths.sh"
mkrepo l2miss '{"layout": 2}'
mkrepo bad3 '{"layout": 3}'
mkrepo badstr '{"layout": "2"}'
mkrepo badbool '{"layout": true}'
mkrepo badfloat '{"layout": 2.0}'
mkrepo badnull '{"layout": null}'
mkrepo badlist '[2]'
mkrepo malformed '{"layout": 2'
mkdir -p "$D/nogit/sub"

# Odd paths: trailing space, non-UTF-8 byte, symlinked engine directory.
mkrepo "sp "
mkrepo "u8_$(printf '\377')"
mkrepo l2link '{"layout": 2}'
mkdir -p "$D/l2link/.fulcrumaxe" "$D/l2link_target"
ln -s ../../l2link_target "$D/l2link/.fulcrumaxe/engine"
copy_engine "$D/l2link_target"
mkrepo l2dangling '{"layout": 2}'
mkdir -p "$D/l2dangling/.fulcrumaxe"
ln -s ../../nowhere "$D/l2dangling/.fulcrumaxe/engine"
