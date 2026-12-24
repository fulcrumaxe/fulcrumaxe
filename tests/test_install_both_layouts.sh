#!/usr/bin/env bash
# tests/test_install_both_layouts.sh -- install the engine into a scratch git repo
# in BOTH layouts with the real bootstrap, then run a smoke check and a small
# test subset against what was installed, from the installed location, with no
# environment help. CI runs this as the job "install-layouts (both layouts)",
# which is a required check, so a change that breaks either layout cannot merge
# on a green run.
#
#   bash tests/test_install_both_layouts.sh            # both layouts
#   bash tests/test_install_both_layouts.sh 2          # one layout
#
# Needs python3 with requirements.txt installed. No network: gh is a stub that
# fails, and the bootstrap runs from this checkout (--repo gives the slug).
#
# Per layout, in the scratch repo:
#   install      bootstrap exits 0 and records the layout it was asked for
#   smoke        fx_engine.server imports from the installed engine dir with
#                FX_* unset, so layout is found from the install record alone
#   subset       paths resolve the same way from shell and Python (cwd = project);
#                every hook command in .claude/settings.json names a file that
#                exists; the user's own files are untouched; fx-doctor is clean;
#                the ownership manifest only lists files that are present
# A check that cannot run counts as a failure, never as a skip.
set -uo pipefail
export FX_SKIP_MEMORY_SEED=1  # real bootstrap runs must not seed the developer's own Claude memory

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
BOOTSTRAP="$REPO_ROOT/loop-bootstrap/bootstrap.sh"
LAYOUTS=("${@:-1 2}")
[ $# -eq 0 ] && LAYOUTS=(1 2)

WORK="$(mktemp -d)"; WORK="$(readlink -f "$WORK")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp"
printf '#!/bin/sh\nexit 1\n' > "$WORK/bin/gh"; chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH" TMPDIR="$WORK/tmp" BOOTSTRAP_SKIP_TEAMLOG=1
# Nothing from the caller may pick the layout or the paths for the checks below.
unset LOOP_BOOTSTRAP_LAYOUT FX_LAYOUT FX_PROJECT_ROOT FX_ENGINE_DIR

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }
check() { local d="$1"; shift; if "$@" >"$WORK/check.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/        /' "$WORK/check.out" | tail -15; fi; }

# Compares what a fresh shell and a fresh Python (cwd = project root, nothing in
# the environment) say the layout, project root and engine dir are.
paths_agree() { # <project> <layout> <engine>
  local proj="$1" lay="$2" eng="$3" sh py
  sh="$(cd "$proj" && bash -c 'source "$1" && fx_require_project_root && echo "$FX_LAYOUT $FX_PROJECT_ROOT $FX_ENGINE_DIR"' _ "$eng/scripts/lib/fx-paths.sh")" || return 1
  py="$(cd "$proj" && PYTHONPATH="$eng/fx_engine" python3 -c 'import fx_paths as p; print(p.layout(), p.require_project_root(), p.engine_dir())')" || return 1
  echo "shell:  $sh"; echo "python: $py"
  [ "$sh" = "$py" ] && [ "$sh" = "$lay $proj $eng" ]
}

# Every .claude/settings.json hook command names a script under the project that exists.
hooks_resolve() { # <project>
  python3 - "$1" <<'PY'
import json, re, sys
proj = sys.argv[1]
d = json.load(open(proj + "/.claude/settings.json"))
n = bad = 0
for ents in d.get("hooks", {}).values():
    for e in ents:
        for h in e.get("hooks", []):
            for rel in re.findall(r'\$CLAUDE_PROJECT_DIR/([^"\s]+)', h.get("command", "")):
                n += 1
                import os
                if not os.path.isfile(os.path.join(proj, rel)):
                    bad += 1; print("missing hook target:", rel)
if n == 0:
    sys.exit("no hook command carries a $CLAUDE_PROJECT_DIR path: nothing was checked")
sys.exit(1 if bad else 0)
PY
}

# Every script path an installed engine command doc tells the agent to run or
# open (`bash scripts/X`, `python3 scripts/X`, `scripts/X` in backticks) exists
# in the project, so the doc works in this layout. Paths through $ENGINE_ROOT
# name the engine checkout, not the project, and are not checked here.
commands_resolve() { # <project>
  python3 - "$1" <<'PY'
import glob, os, re, sys
proj = sys.argv[1]
pat = re.compile(r'(?:\b(?:bash|python3) |`)((?:\.fulcrumaxe/engine/)?scripts/[A-Za-z][^\s`"\')]*)')
n = bad = 0
for f in sorted(glob.glob(proj + "/.claude/commands/*.md")):
    for ln, line in enumerate(open(f), 1):
        for m in pat.finditer(line):
            rel = m.group(1).rstrip(".,;:")
            n += 1
            if not os.path.exists(os.path.join(proj, rel)):
                bad += 1; print("%s:%d names %s, which is not in this install" % (os.path.basename(f), ln, rel))
if n == 0:
    sys.exit("no command doc names a scripts/ path: nothing was checked")
print(n, "script paths checked")
sys.exit(1 if bad else 0)
PY
}

# Every path the ownership manifest lists exists in the project.
manifest_files_present() { # <project>
  python3 - "$1" <<'PY'
import json, os, sys
proj = sys.argv[1]
m = json.load(open(proj + "/.autonomous-team/engine-files.json"))
files = m["files"] if isinstance(m, dict) else m
paths = [f["path"] if isinstance(f, dict) else f for f in files]
miss = [p for p in paths if not os.path.lexists(os.path.join(proj, p))]
if not paths:
    sys.exit("manifest lists no files")
print(len(paths), "listed;", len(miss), "missing", miss[:5])
sys.exit(1 if miss else 0)
PY
}

# A reinstall gives only the engine's own copies the installed paths: a line a
# person added to a card and a card of their own keep theirs, and a card an
# older install wrote and nobody changed is brought up to date.
persons_cards_kept() { # <project> <layout>
  local proj="$1" lay="$2" pre="" note="Then run scripts/preflight-fast.sh, our own copy."
  [ "$lay" = 2 ] && pre="fx-"
  local dir="$proj/.claude/agents"
  echo "$note" >> "$dir/${pre}executor.md"
  printf 'My agent: bash scripts/preflight-fast.sh\n' > "$dir/fx-mine.md"
  cp "$dir/fx-mine.md" "$WORK/mine"
  if [ "$lay" = 2 ]; then
    # What an earlier installer left: the engine's names without the engine folder,
    # recorded in the manifest as its own.
    python3 - "$proj" <<'PY' || return 1
import hashlib, json, sys
proj, rel = sys.argv[1], ".claude/agents/fx-acceptance-tester.md"
text = open(proj + "/" + rel).read()
assert ".fulcrumaxe/engine/scripts/preflight-fast.sh" in text, "the card names no engine gate"
old = text.replace(".fulcrumaxe/engine/", "").encode()
open(proj + "/" + rel, "wb").write(old)
path = proj + "/.autonomous-team/engine-files.json"
m = json.load(open(path))
hits = [f for f in m["files"] if f["path"] == rel]
assert hits, "the manifest does not list the card"
hits[0]["sha256"] = hashlib.sha256(old).hexdigest()
json.dump(m, open(path, "w"))
PY
  fi
  bash "$BOOTSTRAP" --repo acme/widget "$proj" >"$WORK/cards$lay.log" 2>&1 || { tail -15 "$WORK/cards$lay.log"; return 1; }
  grep -qxF "$note" "$dir/${pre}executor.md" || { echo "the added line was changed or lost"; return 1; }
  cmp "$dir/fx-mine.md" "$WORK/mine" || { echo "the person's own card was changed"; return 1; }
  [ "$lay" = 1 ] || grep -q '\.fulcrumaxe/engine/scripts/preflight-fast\.sh' "$dir/fx-acceptance-tester.md" \
    || { echo "the unchanged older card was not updated"; return 1; }
}

for L in "${LAYOUTS[@]}"; do
  echo "=== layout $L ==="
  P="$WORK/l$L"
  mkdir -p "$P/scripts"
  git init -q "$P"
  printf '# my project\n' > "$P/CLAUDE.md"
  printf 'echo mine\n' > "$P/scripts/deploy.sh"
  git -C "$P" add -A
  git -C "$P" -c user.name=ci -c user.email=ci@example.invalid commit -q -m base
  if [ "$L" = 2 ]; then ENG="$P/.fulcrumaxe/engine"; else ENG="$P"; fi

  echo "--- install ---"
  if bash "$BOOTSTRAP" --repo acme/widget --layout "$L" "$P" >"$WORK/boot$L.log" 2>&1; then
    ok "bootstrap --layout $L exits 0"
  else
    bad "bootstrap --layout $L exits 0"; tail -25 "$WORK/boot$L.log"; continue
  fi
  check "install record says layout $L" python3 -c '
import json, sys
v = json.load(open(sys.argv[1])).get("layout", 1)
sys.exit(0 if v == int(sys.argv[2]) else "layout %r" % v)' "$P/.autonomous-team/engine-install.json" "$L"
  check "engine tree is where layout $L puts it" test -f "$ENG/fx_engine/server.py" -a -f "$ENG/hooks/sandbox.py" -a -f "$ENG/scripts/start-the-day.sh"
  if [ "$L" = 2 ]; then
    check "layout 2 leaves no engine copy at the project root" test ! -e "$P/fx_engine" -a ! -e "$P/hooks" -a ! -e "$P/templates"
  fi

  echo "--- smoke ---"
  check "fx_engine.server imports from the installed engine (no FX_* set)" \
    bash -c 'cd "$1" && PYTHONDONTWRITEBYTECODE=1 python3 -c "import fx_engine.server"' _ "$ENG"
  check "the installed hook script starts" python3 -m py_compile "$ENG/hooks/sandbox.py"

  echo "--- test subset ---"
  check "shell and Python resolve layout $L, project and engine alike" paths_agree "$P" "$L" "$ENG"
  check "every settings.json hook command names a file that exists" hooks_resolve "$P"
  check "every script path in an installed command doc exists in layout $L" commands_resolve "$P"
  check "agent cards, commands and protocol name only what layout $L installs" \
    python3 "$REPO_ROOT/tests/installed_text_paths.py" "$P" "$L" "$REPO_ROOT/tests/installed_text_paths.known"
  check "ownership manifest lists only files that are there" manifest_files_present "$P"
  check "user's CLAUDE.md first line and scripts/deploy.sh survive" \
    bash -c 'test "$(head -1 "$1/CLAUDE.md")" = "# my project" && test "$(cat "$1/scripts/deploy.sh")" = "echo mine"' _ "$P"
  check "fx-doctor collisions is clean on the fresh install" \
    bash "$ENG/scripts/fx-doctor.sh" collisions --repo-root "$P" --engine-root "$REPO_ROOT" --repo acme/widget
  check "a second bootstrap leaves the install as it was" \
    bash -c 'before="$(cd "$1" && git status --porcelain | LC_ALL=C sort | sha256sum)"
             bash "$2" --repo acme/widget "$1" >"$3" 2>&1 || exit 1
             after="$(cd "$1" && git status --porcelain | LC_ALL=C sort | sha256sum)"
             [ "$before" = "$after" ] || { echo "second run changed the tree"; exit 1; }' \
      _ "$P" "$BOOTSTRAP" "$WORK/again$L.log"
  check "a reinstall leaves what a person wrote and updates an unchanged card" persons_cards_kept "$P" "$L"
done

echo ""
echo "install layouts: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] && [ "$PASS" -gt 0 ]
