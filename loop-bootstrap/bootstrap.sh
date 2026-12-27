#!/usr/bin/env bash
# bootstrap.sh — install the autonomous loop kit into a target repo
#
# Usage:
#   bash loop-bootstrap/bootstrap.sh --repo OWNER/NAME /path/to/target-repo
#   bash loop-bootstrap/bootstrap.sh --repo OWNER/NAME --dry-run /path/to/target-repo
#   bash loop-bootstrap/bootstrap.sh --repo OWNER/NAME --force /path/to/target-repo
#
# Idempotent: re-running on an already-bootstrapped repo produces no diff.
#
# Flags:
#   --repo OWNER/NAME   Target repo identifier — sed-replaces source-repo
#                        identifier in copied agent/template/script files.
#                        REQUIRED to avoid agents pointing at the wrong repo.
#   --dry-run           Print planned actions without writing.
#   --force             Allow overwrite of populated .claude/agents/ in target.
#   --adopt             Let the engine's files take over paths that already
#                        exist in the target with different content. Without
#                        it, such a clash stops the install before anything is
#                        written (exit 3, paths listed). Originals are saved
#                        under .autonomous-team/adopted-originals/. See the
#                        "Clash preflight" block below.
#                        Ownership: every file this install writes is recorded
#                        in .autonomous-team/engine-files.json (path + sha256).
#                        On an update, files recorded there are the engine's to
#                        replace; a file NOT recorded there is the user's and is
#                        refused (exit 3) unless --adopt. A recorded file the
#                        user has since edited is saved to adopted-originals/
#                        and reported before it is replaced.
#   --layout 1|2        Which project layout to write. Default: layout 2 on a
#                        repo with no engine install, and whatever layout an
#                        existing install records (an install is never moved
#                        by this flag; a mismatch stops the run, exit 1).
#                        Layout 1 puts the engine at the project root; layout 2
#                        puts it under .fulcrumaxe/engine/ and prefixes agent
#                        and command files with fx-. LOOP_BOOTSTRAP_LAYOUT sets
#                        the same thing from the environment.
#   --migrate-layout    Move an existing layout 1 install to layout 2 (NS-B5).
#                        Installs the layout 2 copy, rewrites hook commands,
#                        moves the old engine files that are still exactly what
#                        the install wrote (and tracked by git), leaves every
#                        file you edited where it is, writes forwarding shims
#                        and .fulcrumaxe/engine/migration-report.md, and stamps
#                        layout 2 last. Idempotent: on layout 2 it does nothing.
#                        Refuses while an agent run is live. With --dry-run it
#                        prints the plan only. See loop-bootstrap/migrate_layout.py.
#   --simulate-missing <relative-path>
#                        TEST-ONLY. After install, removes <relative-path>
#                        from the target so the post-install import-smoke
#                        test below can be exercised against a deliberately
#                        broken install (D#1890 Spec §1.8). Never use this
#                        in a real bootstrap.
#
# After install:
#   cd <target> && claude
#   /start-the-day   ← runs scripts/start-the-day.sh and drives the day
#
# --- D#1890: derived, not hand-maintained -----------------------------------
# The payload this script installs (fx_engine/, scripts/, hooks/,
# .claude/agents/*.md, .claude/commands/*.md, requirements.txt* — see
# open-source/MANIFEST.md's BOOTSTRAP_PATHS block) is derived directly from
# the live tree at install time, not from a second hand-frozen copy living
# under loop-bootstrap/. A hand-frozen copy is what this repo shipped for
# three months without anyone noticing 79 of 239 fx_engine/*.py files had
# drifted and the shipped engine's server.py imported a package that had
# already been archived. A file that isn't a second copy can't drift from
# the first. See the Discussion for the full case.
#
# One file remains hand-maintained on purpose, not by oversight (D#2598):
# scripts/start-dashboard.sh is a DELIBERATE project-agnostic variant of a
# file that also exists live, not a stale copy of it — it delegates to a real
# fulcrumaxe checkout for the actual dashboard code (fx_engine/, dashboard/),
# neither of which ships to a bootstrapped target (dashboard/ — the Vite
# frontend and SSE bridge — is not part of BOOTSTRAP_PATHS at all). The live
# copy at the same path has no such fallback; it assumes the frontend it
# starts is sitting right there.
#
# scripts/start-the-day.sh and scripts/merge-and-hook.sh used to be classified
# the same way, but both were audited against what actually ships: every
# dependency either reads identity from scripts/lib/repo-resolve.sh /
# .autonomous-team/project.json already (start-the-day.sh) or lives under
# scripts/lib/ and ships in the same BOOTSTRAP_PATHS scripts/ entry
# (merge-and-hook.sh's two-gate-check.sh, ci-status-check.sh,
# pr-dependents.sh, merge-gate-labels.sh, resolve-pr-discussion.sh, and
# post-merge-hook.sh itself). Neither needed a hand-maintained twin — they
# now ship live like everything else under scripts/, and their
# loop-bootstrap/scripts/ copies are gone. Every other loop-bootstrap/ file
# that used to duplicate a live path was archived — see
# archive/loop-bootstrap-snapshot-2026-08-17/README.md and
# open-source/bootstrap-classification.md for the per-file classification.
# ------------------------------------------------------------------------

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

# scripts/ ships as a whole-directory BOOTSTRAP_PATHS entry (see
# open-source/MANIFEST.md), so this resolves the same way in an engine
# clone and in an exported/plugin-installed tree, where open-source/ is
# absent but scripts/ still sits alongside loop-bootstrap/. Fail loudly if
# it's missing rather than silently falling back to a GNU-only sed call.
PLATFORM_COMPAT_LIB="$REPO_ROOT/scripts/lib/platform-compat.sh"
if [[ ! -f "$PLATFORM_COMPAT_LIB" ]]; then
  echo "ERROR: missing $PLATFORM_COMPAT_LIB — bootstrap cannot run without its platform-compat helpers" >&2
  exit 1
fi
# shellcheck source=../scripts/lib/platform-compat.sh
source "$PLATFORM_COMPAT_LIB"

MANIFEST_FILE="$REPO_ROOT/open-source/MANIFEST.md"
MANIFEST_PATHS_LIB="$REPO_ROOT/open-source/lib/manifest_paths.sh"
RSYNC_EXCLUDES_LIB="$REPO_ROOT/open-source/lib/rsync-excludes.sh"
# open-source/ never ships (it's MANIFEST.md's own exclusion, defended by
# verify-export.sh's check_excluded_dir "open-source") -- BOOTSTRAP_PATHS
# and RSYNC_EXCLUDES below are resolved from it when it's present (an
# engine clone) or from this generated, comment-free data file that
# export.sh bakes into an exported/plugin-installed loop-bootstrap/ when
# it isn't. See the resolution block right before BOOTSTRAP_PATHS is used.
GENERATED_PATHS_FILE="$SCRIPT_DIR/bootstrap-paths.generated"

# Source repo identifier — the literal string rewrite_tree_identifiers's sed
# searches for and replaces with --repo's value in every installed file.
#
# This MUST equal whatever slug is actually embedded in the BOOTSTRAP_PATHS
# corpus (fx_engine/, scripts/, hooks/, agents/, commands/) today — not "the
# current correct repo identity". Those two sound the same but aren't: large
# parts of the corpus still literally carry the pre-rename
# "autonomous-agent-7/autonomous-forever" slug (it was never migrated to
# "autonomous-agent-7/fulcrumaxe" file-by-file — see D#1893, filed by D#1890
# PR 1 for exactly this gap). Resolving this value from
# .autonomous-team/project.json instead — which correctly holds the *current*
# slug — silently breaks the rewrite for the whole corpus: the sed search key
# no longer matches anything, so every installed file ships with the stale
# slug untouched. Confirmed by running tests/test_loop_bootstrap_extended.sh's
# PORTABILITY assertions against that approach before reverting it.
#
# LOOP_BOOTSTRAP_SOURCE_REPO overrides this for tests only. In an exported
# tree (not this checkout), open-source/export.sh's identifier pass has
# already rewritten both this literal and the corpus's matching literal to
# the same export placeholder (IDENTIFIER-RULES.txt), which keeps the sed
# self-consistent there too — see item 8's amendment on D#1872.
#
# tests/test_loop_bootstrap_extended.sh's "SOURCE_REPO drift" check fails
# loudly if this literal and the corpus's actual embedded slug ever
# diverge (e.g. after a future rename touches one but not the other) —
# that's the check this Discussion's item 8 asks for in place of silent
# staleness.
SOURCE_REPO="${LOOP_BOOTSTRAP_SOURCE_REPO:-autonomous-agent-7/autonomous-forever}"

# Paths that must keep naming the engine's own identity instead of being
# rewritten to the adopter's --repo value — e.g. scripts/engine-sync/, which
# is how a target pulls future updates and must keep pointing at the real
# upstream engine, not at itself. rewrite_tree_identifiers below and
# tests/test_loop_bootstrap_extended.sh's drift check both read this one
# file, so the rewrite pass and the test that checks it can never carry two
# copies of the exception list that quietly disagree (D#2614).
#
# Resolved from $SCRIPT_DIR the same way GENERATED_PATHS_FILE is, a few
# lines above — this file never ships into a target (loop-bootstrap/ isn't
# in BOOTSTRAP_PATHS), so it stays engine-side only.
ENGINE_IDENTITY_ALLOWLIST_FILE="$SCRIPT_DIR/engine-identity-allowlist.txt"
ENGINE_IDENTITY_ALLOWLIST=()
if [[ ! -s "$ENGINE_IDENTITY_ALLOWLIST_FILE" ]]; then
  echo "ERROR: missing or empty $ENGINE_IDENTITY_ALLOWLIST_FILE" >&2
  echo "       the identifier rewrite refuses to run without an explicit" >&2
  echo "       exception list — a silent blanket rewrite over every" >&2
  echo "       installed file is exactly the defect this list exists to" >&2
  echo "       prevent (it would rewrite scripts/engine-sync/'s upstream" >&2
  echo "       reference to the adopter's own slug, breaking their update" >&2
  echo "       path)." >&2
  exit 1
fi
while IFS= read -r _engine_allow_line; do
  [[ -z "$_engine_allow_line" || "$_engine_allow_line" == \#* ]] && continue
  ENGINE_IDENTITY_ALLOWLIST+=("$_engine_allow_line")
done < "$ENGINE_IDENTITY_ALLOWLIST_FILE"
if [[ ${#ENGINE_IDENTITY_ALLOWLIST[@]} -eq 0 ]]; then
  echo "ERROR: $ENGINE_IDENTITY_ALLOWLIST_FILE has no entries after stripping" >&2
  echo "       comments and blank lines — refusing to run the identifier" >&2
  echo "       rewrite without at least one real exception." >&2
  exit 1
fi

# _engine_identity_allowlisted <target-relative-path>
# A trailing "/" on an entry matches the whole subtree under it; anything
# else is matched (and may itself be a glob) against the full relative path.
_engine_identity_allowlisted() {
  local rel="$1" entry
  for entry in "${ENGINE_IDENTITY_ALLOWLIST[@]}"; do
    if [[ "$entry" == */ ]]; then
      [[ "$rel" == "$entry"* ]] && return 0
    else
      [[ "$rel" == $entry ]] && return 0
    fi
  done
  return 1
}

DRY_RUN=false
FORCE=false
ADOPT=false
TARGET=""
TARGET_REPO=""
SIMULATE_MISSING=""
TARGET_BRANCH=""
REQUESTED_LAYOUT="${LOOP_BOOTSTRAP_LAYOUT:-}"
MIGRATE=false
PREVIEW_OF=""  # set by scripts/update-apply.sh: the project this target is a temporary copy of
FX_PREVIEW_COPY=false  # set below; never taken from the caller's environment

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    --force) FORCE=true; shift ;;
    --adopt) ADOPT=true; shift ;;
    --simulate-missing)
      SIMULATE_MISSING="${2:-}"; shift 2 || { echo "ERROR: --simulate-missing requires a relative path" >&2; exit 1; } ;;
    --repo)
      TARGET_REPO="${2:-}"; shift 2 || { echo "ERROR: --repo requires OWNER/NAME" >&2; exit 1; } ;;
    --branch)
      TARGET_BRANCH="${2:-}"; shift 2 || { echo "ERROR: --branch requires a branch name" >&2; exit 1; } ;;
    --migrate-layout) MIGRATE=true; shift ;;
    --preview-of)
      PREVIEW_OF="${2:-}"; shift 2 || { echo "ERROR: --preview-of requires a path" >&2; exit 1; } ;;
    --layout)
      REQUESTED_LAYOUT="${2:-}"; shift 2 || { echo "ERROR: --layout requires 1 or 2" >&2; exit 1; } ;;
    -*) echo "Unknown flag: $1" >&2; exit 1 ;;
    *) TARGET="$1"; shift ;;
  esac
done

if [[ -z "$TARGET" ]]; then
  echo "Usage: bash loop-bootstrap/bootstrap.sh --repo OWNER/NAME [--dry-run] [--force] [--adopt] [--layout 1|2] [--migrate-layout] [--branch B] /path/to/target-repo" >&2
  exit 1
fi

if [[ -z "$TARGET_REPO" ]]; then
  echo "ERROR: --repo OWNER/NAME is required (used to rewrite source-repo identifier in installed files)" >&2
  exit 1
fi

# Validate --repo format
if ! (LC_ALL=C; [[ "$TARGET_REPO" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$ ]]); then
  echo "ERROR: --repo must be OWNER/NAME (e.g. acme/my-app), got: $TARGET_REPO" >&2
  exit 1
fi

# Validate --simulate-missing stays inside TARGET. ${VAR:?} at the rm -rf call
# site below only guards against an EMPTY value — it does nothing against a
# value that escapes TARGET via `..` or an absolute path, and this value ends
# up directly in an `rm -rf "$TARGET/$SIMULATE_MISSING"`. Rejecting `..`
# segments and absolute paths here means that call site can only ever delete
# something under TARGET, not something the caller pointed it at outside it.
if [[ -n "$SIMULATE_MISSING" ]]; then
  if [[ "$SIMULATE_MISSING" == /* ]] || [[ "$SIMULATE_MISSING" == *".."* ]]; then
    echo "ERROR: --simulate-missing must be a relative path inside the target, with no '..' segments — got: $SIMULATE_MISSING" >&2
    exit 1
  fi
fi

TARGET="$(realpath "$TARGET")"

# Refuse dangerous targets. Resolve $HOME too, not just the target — a
# symlinked $HOME (NixOS, impermanence, some corp NFS layouts) would
# otherwise never compare equal to the realpath'd target, letting the real
# home directory slip past this guard entirely (security review, PR #1885
# fix round).
HOME_REAL="$(realpath "$HOME" 2>/dev/null || printf '%s' "$HOME")"
if [[ "$TARGET" == "/" ]] || [[ "$TARGET" == "$HOME_REAL" ]]; then
  echo "ERROR: refusing to bootstrap into / or \$HOME — pick a project subdirectory" >&2
  exit 1
fi

# Verify target is a git repo
if ! git -C "$TARGET" rev-parse --git-dir > /dev/null 2>&1; then
  echo "ERROR: $TARGET is not a git repository" >&2
  exit 1
fi

# A preview copy borrows its project's git objects (update-apply.sh sets that up).
# Only such a copy may be judged as that project.
if [[ -n "$PREVIEW_OF" ]]; then
  PREVIEW_OF="$(realpath "$PREVIEW_OF" 2>/dev/null || true)"
  PREVIEW_OBJECTS="$(git -C "${PREVIEW_OF:-/nonexistent}" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/objects"
  if [[ ! -d "$PREVIEW_OBJECTS" ]] || ! grep -qxF "$PREVIEW_OBJECTS" "$TARGET/.git/objects/info/alternates" 2>/dev/null; then
    echo "ERROR: --preview-of names a project that $TARGET is not a preview copy of. Nothing was written." >&2
    exit 1
  fi
fi

# --branch B: install only while B is the checked-out branch of the target,
# so the files land on B and on no other branch. Checked before anything is
# written; a mismatch (or a detached HEAD) leaves $TARGET untouched. Without
# the flag nothing here runs.
if [[ -n "$TARGET_BRANCH" ]]; then
  if ! (LC_ALL=C; [[ "$TARGET_BRANCH" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ ]]); then
    echo "ERROR: --branch is not a valid branch name: $TARGET_BRANCH" >&2
    exit 1
  fi
  CURRENT_BRANCH="$(git -C "$TARGET" symbolic-ref --short -q HEAD 2>/dev/null || true)"
  if [[ "$CURRENT_BRANCH" != "$TARGET_BRANCH" ]]; then
    echo "ERROR: --branch $TARGET_BRANCH, but $TARGET has ${CURRENT_BRANCH:-a detached HEAD} checked out. Check out $TARGET_BRANCH first. $TARGET was not touched." >&2
    exit 1
  fi
fi

# --- Layout (NS-B4) ----------------------------------------------------------
# An install records its layout as the integer key "layout" in
# .autonomous-team/engine-install.json (absent = 1, the engine at the project
# root). A repo that carries no install at all gets layout 2. An existing
# install keeps its layout: this script never moves one.
ENGINE_REL_L2=".fulcrumaxe/engine"
_detect_layout() {
  local j="$TARGET/.autonomous-team/engine-install.json" out
  if [[ -e "$j" || -L "$j" ]]; then
    if ! out="$(python3 - "$j" <<'LAYOUT_PY' 2>&1
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception as e:
    sys.exit("cannot parse %s: %s" % (sys.argv[1], e))
if not isinstance(d, dict):
    sys.exit("%s is not a JSON object" % sys.argv[1])
v = d.get("layout", 1)
if type(v) is not int or v not in (1, 2):
    sys.exit("layout must be 1 or 2, got %r in %s" % (v, sys.argv[1]))
print(v)
LAYOUT_PY
)"; then
      echo "ERROR: $out" >&2
      return 1
    fi
    printf '%s' "$out"
    return 0
  fi
  # No stamp. Never conclude "fresh" from a missing stamp or marker alone: an
  # existing install must not get a second engine copy beside the first.
  #   layout 1 evidence: the Team Lead marker in CLAUDE.md; a root fx_engine/;
  #     the ownership manifest listing no .fulcrumaxe/engine path; backend/ (the
  #     engine's pre-rename package) beside that manifest or beside
  #     scripts/start-the-day.sh.
  #   layout 2 evidence: the v2 marker, or a .fulcrumaxe/engine directory.
  #   Both kinds, or a lone root scripts/start-the-day.sh with nothing else
  #   (some engine files, not a consistent install): ambiguous, refuse (rc 2).
  local l1=0 l2=0 weak=0 man="$TARGET/.autonomous-team/engine-files.json" has_man=0
  grep -qxF '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->' "$TARGET/CLAUDE.md" 2>/dev/null && l1=1
  [[ -d "$TARGET/fx_engine" ]] && l1=1
  if [[ -e "$man" || -L "$man" ]]; then
    has_man=1
    if grep -q '"\.fulcrumaxe/engine/' "$man" 2>/dev/null; then l2=1; else l1=1; fi
  fi
  if [[ -d "$TARGET/backend" ]] && { [[ "$has_man" == 1 ]] || [[ -f "$TARGET/scripts/start-the-day.sh" ]]; }; then l1=1; fi
  [[ -f "$TARGET/scripts/start-the-day.sh" ]] && weak=1
  grep -qxF '<!-- FULCRUMAXE:BEGIN v2 -->' "$TARGET/CLAUDE.md" 2>/dev/null && l2=1
  [[ -d "$TARGET/.fulcrumaxe/engine" ]] && l2=1
  if [[ "$l1" == 1 && "$l2" == 1 ]]; then
    echo "layout is ambiguous: $TARGET has both layout 1 and layout 2 engine files and no engine-install.json to say which. Refusing to install a second engine copy. Remove one of them first" >&2
    return 2
  fi
  if [[ "$l1" == 1 ]]; then printf '1'; return 0; fi
  if [[ "$l2" == 1 ]]; then printf '2'; return 0; fi
  if [[ "$weak" == 1 ]]; then
    echo "layout is ambiguous: $TARGET has scripts/start-the-day.sh but no engine-install.json, manifest or marker. If this is a layout 1 engine install pass --layout 1; if the file is yours, move it. Refusing to install a second engine copy" >&2
    return 2
  fi
  printf '2'
}
MIG_TMP=""
if [[ "$MIGRATE" == "true" ]]; then
  if [[ -n "$REQUESTED_LAYOUT" && "$REQUESTED_LAYOUT" != "2" ]]; then
    echo "ERROR: --migrate-layout moves an install to layout 2; --layout $REQUESTED_LAYOUT contradicts it. $TARGET was not touched." >&2
    exit 1
  fi
  REQUESTED_LAYOUT=""
  MIG_TMP="$(mktemp -d)"
  MIG_RC=0
  python3 "$SCRIPT_DIR/migrate_layout.py" plan "$TARGET" "$REPO_ROOT" "$TARGET_REPO" "$MIG_TMP/plan.json" $([[ "$DRY_RUN" == "true" ]] && echo --dry-run) || MIG_RC=$?
  if [[ "$MIG_RC" -ne 0 ]]; then
    rm -rf "$MIG_TMP"
    [[ "$MIG_RC" -eq 11 ]] && exit 0
    exit "$MIG_RC"
  fi
fi
if [[ -n "$REQUESTED_LAYOUT" && "$REQUESTED_LAYOUT" != "1" && "$REQUESTED_LAYOUT" != "2" ]]; then
  echo "ERROR: --layout must be 1 or 2, got: $REQUESTED_LAYOUT" >&2
  exit 1
fi
LAYOUT_RC=0
LAYOUT="$(_detect_layout)" || LAYOUT_RC=$?
if [[ "$LAYOUT_RC" -ne 0 ]]; then
  # Ambiguous with no stamp: an explicit --layout 1 adds no second copy; anything
  # else refuses.
  if [[ "$LAYOUT_RC" -eq 2 && "$REQUESTED_LAYOUT" == "1" ]]; then
    LAYOUT=1
  else
    echo "       $TARGET was not touched." >&2
    exit 1
  fi
fi
if [[ -n "$REQUESTED_LAYOUT" && "$REQUESTED_LAYOUT" != "$LAYOUT" ]]; then
  if [[ -e "$TARGET/.autonomous-team/engine-install.json" ]] \
     || [[ "$LAYOUT" == "1" && ( -d "$TARGET/fx_engine" || -e "$TARGET/.autonomous-team/engine-files.json" ) ]] \
     || grep -qxF '<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->' "$TARGET/CLAUDE.md" 2>/dev/null; then
    echo "ERROR: $TARGET already carries a layout $LAYOUT install; --layout $REQUESTED_LAYOUT would not move it. $TARGET was not touched." >&2
    exit 1
  fi
  LAYOUT="$REQUESTED_LAYOUT"
fi
# Migrating: the layout 2 copy is written beside the layout 1 one; the stamp stays
# layout 1 until migrate_layout.py finish moves the old files and stamps 2.
[[ "$MIGRATE" == "true" ]] && LAYOUT=2
if [[ "$LAYOUT" == "2" ]]; then ENGINE_REL="$ENGINE_REL_L2"; else ENGINE_REL=""; fi

# The engine's section of CLAUDE.md. Layout 2 owns a short section under its own
# markers; the full protocol goes to $ENGINE_REL/PROTOCOL.md and is imported.
TL_START_MARKER="<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_START -->"
TL_END_MARKER="<!-- LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_END -->"
if [[ "$LAYOUT" == "2" ]]; then
  TL_START_MARKER="<!-- FULCRUMAXE:BEGIN v2 -->"
  TL_END_MARKER="<!-- FULCRUMAXE:END -->"
fi

# fx_dest <installed-rel>: set FX_D to where that payload path lands. Layout 1
# is the identity. Layout 2 puts the engine's trees under $ENGINE_REL and gives
# agents and commands an fx- prefix; a trailing slash (a directory) is kept.
FX_D=""
fx_dest() {
  FX_D="$1"
  [[ "$LAYOUT" == "2" ]] || return 0
  case "$1" in
    fx_engine|fx_engine/*|scripts|scripts/*|hooks|hooks/*|schemas|schemas/*|templates|templates/*|requirements.txt)
      FX_D="$ENGINE_REL/$1" ;;
    .claude/agents/*.md|.claude/commands/*.md)
      FX_D="${1%/*}/fx-${1##*/}" ;;
  esac
}
# fx_eng: the directory the engine's trees live in, in whichever tree TARGET
# currently names (the real repo, or the stage).
fx_eng() { if [[ -n "$ENGINE_REL" ]]; then printf '%s' "$TARGET/$ENGINE_REL"; else printf '%s' "$TARGET"; fi; }
# fx_payload_name <file>: the installed file name for an agent or command.
fx_payload_name() { if [[ "$LAYOUT" == "2" ]]; then printf 'fx-%s' "$(basename "$1")"; else basename "$1"; fi; }

# Platform preflight (D#2263) — refuse here, before this script writes
# anything to $TARGET, if a utility bootstrap depends on later (today: an
# in-place sed) is missing or behaves in a way platform-compat.sh's shims
# can't drive. Without this, a host whose sed can't do what
# rewrite_tree_identifiers needs would fail at that step instead — by
# which point rsync_bootstrap_dir() has already populated $TARGET with a
# fully working-looking repo still pointing at $SOURCE_REPO.
if ! pc_preflight; then
  echo "ERROR: platform preflight failed — see above. $TARGET was not touched." >&2
  exit 1
fi

# .claude/agents/ install mode:
#   Default: skip individual agent files that already exist in the target (project-local overrides preserved).
#   --force:  overwrite all agent files unconditionally.

# The engine's seeded memories go to the user's own Claude Code project memory
# for the repo's REAL checkout path, never into the repo. Claude Code's slug is
# the absolute path with every non-alphanumeric character replaced by "-".
# $TARGET is the real path here (the staging swap below happens later and does
# not change it). scripts/seed-memories.sh does the merge; this is for messages.
TARGET_SLUG=$(printf '%s' "$(cd "$TARGET" 2>/dev/null && pwd -P || printf '%s' "$TARGET")" | sed 's/[^A-Za-z0-9]/-/g')
MEMORY_DEST="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/${TARGET_SLUG}/memory"
# The seed files themselves travel inside the engine tree, here, so a later
# start in a moved checkout can seed again.
MEMORY_SEED_REL="templates/memory-seed"

# fx_unlink <path>: remove <path> if it is a symlink, so the write that follows
# creates a new file there instead of writing through the link.
fx_unlink() { if [[ -L "$1" ]]; then rm -f "$1"; fi; }

do_install() {
  local src="$1"
  local dst_dir="$2"
  local dst="$dst_dir/${3:-$(basename "$src")}"

  # Skip symlinks (CWE-61 — don't dereference into source bundle)
  if [[ -L "$src" ]]; then
    echo "[skip] not copying symlink: $src"
    return
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would copy: $src → $dst"
    return
  fi

  mkdir -p "$dst_dir"
  fx_unlink "$dst"
  cp -P "$src" "$dst"
  # cp propagates the source file's mode bits, including a read-only source
  # (a verify_tree_build tree, a Nix store path, a restrictive CI checkout).
  # Restore owner-write on the copy without touching the executable bit.
  chmod u+w "$dst"
  case "$dst_dir" in
    */.claude/agents|*/.claude/commands) engine_card_paths "$dst" ;;
  esac
}

# engine_card_paths <file>: layout 2 only, and only for a copy of an engine card
# or command this run has just made. A card already in the project is never
# given to it: what a person wrote there names the person's own files.
engine_card_paths() {
  [[ "$LAYOUT" == "2" && ! -L "$1" ]] || return 0
  python3 -I "$SCRIPT_DIR/card_paths.py" "$REPO_ROOT" "$ENGINE_REL" "$1"
}

# List, but do not install, agent files with an upstream update the target
# already has a (differing) local copy of — collected into AGENT_UPSTREAM_UPDATES
# and reported once at the end instead of a silent per-file skip line
# (D#1890 Spec §4.1 — product-owner's finding: the old per-file
# "[=] agent file already exists, skipping" line gave an adopter re-running
# bootstrap monthly zero visibility into 12 months of agent improvements
# they never received).
AGENT_UPSTREAM_UPDATES=()

do_install_agent() {
  # Like do_install, but skips the file if it already exists in dst_dir (unless FORCE=true).
  # Used for .claude/agents/ to preserve project-local customisations across re-bootstraps.
  local src="$1"
  local dst_dir="$2"
  local name; name="$(fx_payload_name "$src")"
  local dst="$dst_dir/$name"

  if [[ "$FORCE" != "true" ]] && [[ -f "$dst" ]] \
     && ! _pf_in_list ".claude/agents/$name" ${PF_AGENT_REPLACE[@]+"${PF_AGENT_REPLACE[@]}"}; then
    # $dst went through rewrite_tree_identifiers on install; $src (the
    # engine's copy) never does. On a target whose --repo slug differs from
    # the engine's, a raw cmp of the two therefore differs for every agent
    # file regardless of whether its upstream content actually changed
    # (D#2355). Rewrite a throwaway copy of $src the same way $dst was
    # rewritten so both sides of the comparison are post-rewrite.
    local rewrite_tmp
    rewrite_tmp="$(mktemp -d)"
    cp -P "$src" "$rewrite_tmp/$(basename "$src")"
    rewrite_tree_identifiers "$rewrite_tmp"
    engine_card_paths "$rewrite_tmp/$(basename "$src")"
    if ! cmp -s "$rewrite_tmp/$(basename "$src")" "$dst"; then
      AGENT_UPSTREAM_UPDATES+=("$name")
      printf '%s\n' ".claude/agents/$name" >> "$PF_KEPT_FILE"
    fi
    rm -rf "$rewrite_tmp"
    return
  fi
  do_install "$src" "$dst_dir" "$name"
}

do_install_dir() {
  local src_dir="$1"
  local dst_dir="$2"

  for f in "$src_dir"/*; do
    [[ -f "$f" ]] || continue
    do_install "$f" "$dst_dir"
  done
}

# Rsync a BOOTSTRAP_PATHS directory entry from the live tree into the
# target, inheriting the same excludes the public export uses
# (open-source/lib/rsync-excludes.sh) plus any entry-scoped extras passed
# in $3+ (e.g. the deliberate-variant scripts that must come from
# loop-bootstrap/ instead of live, and scripts/memory-triage/, which is not
# yet safe to derive wholesale — see the comment at its call site).
rsync_bootstrap_dir() {
  local src_dir="$1"
  local dst_dir="$2"
  shift 2
  local extra_excludes=("$@")

  if [[ ! -d "$src_dir" ]]; then
    echo "warn: source dir missing, skipping: $src_dir" >&2
    return
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    local n
    n=$(find "$src_dir" -type f | wc -l)
    echo "[dry-run] would rsync ~${n} file(s) → $dst_dir/"
    return
  fi

  mkdir -p "$dst_dir"
  # --chmod=Fu+w: rsync -a preserves source file modes (same propagation
  # issue as cp -P in do_install above) — force owner-write on every copied
  # file without touching the executable bit or directory modes.
  rsync -a --chmod=Fu+w "${RSYNC_EXCLUDES[@]}" "${extra_excludes[@]}" "$src_dir/" "$dst_dir/"
}

# Apply the source→target repo-identifier rewrite to every text file under
# *dir*. This is the step that closes the "bulk rsync bypasses the rewrite"
# defect D#1890 documents: rsync_bootstrap_dir() above copies whole
# directory trees in one shot, so a per-file rewrite hook (the old
# do_install()'s inline sed calls) never sees most of the payload. Running
# once, post-copy, over every directory bootstrap actually wrote to closes
# that gap regardless of which install path a file came through.
#
# This is still the 4-pattern sed rewrite that predates this PR, not the
# full 9-rule IDENTIFIER-RULES.txt table — unifying onto that table is
# D#1890 PR 2 (security-expert's S3, promoted to a precondition for a
# gate-clean payload, not required for PR 1 to land — see Implementation
# Notes: "Do not try to make PR 1 gate-clean on its own"). PR 1's exit bar
# is a strictly lower unallowlisted-hit count than today's loop-bootstrap/,
# not a clean gate.
#
# The rewrite is content-gated now, not extension-gated (D#2207): `grep -Iq`
# (skip binaries) is the real safety check, so do not re-add an extension
# allowlist here as a "safety" improvement — it only re-opens the gap it closed.
# D#2598 fix-round item 2(b): this project has used THREE full slugs for
# itself over time — the pre-rename SOURCE_REPO (autonomous-agent-7/
# autonomous-forever), the current Discussion-plane slug
# (autonomous-agent-7/fulcrumaxe), and the code-plane slug (fulcrumaxe/
# fulcrumaxe) once the two-plane cutover set code_repo. A reviewer's real
# `acme/widget` install had 79 mentions of autonomous-agent-7/fulcrumaxe
# in .claude/agents/ alone, because only the pre-rename slug was ever being
# rewritten. All three (and their split owner/name GraphQL forms) are
# rewritten to the adopter's single --repo value now — an adopter's project
# uses one repo for both planes unless its own project.json says otherwise.
#
# This intentionally does NOT touch scripts/update-check.sh's
# DEFAULT_ENGINE_REPO or loop-bootstrap/bootstrap.sh's own ENGINE_CANONICAL_REPO
# (the latter never ships to a target at all — loop-bootstrap/ isn't part of
# BOOTSTRAP_PATHS). Both name the actual upstream ENGINE repo an adopter's
# install should keep checking for updates against, never the adopter's own
# fork — see update-check.sh's own comment for how it keeps that literal out
# of this function's reach.
rewrite_tree_identifiers() {
  local dir="$1" name_glob="${2:-*}"
  [[ -d "$dir" ]] || return 0
  local target_owner="${TARGET_REPO%/*}"
  local target_name="${TARGET_REPO#*/}"

  # Every full slug this project has used for its own identity, oldest
  # first. Order matters only in that the full-slug pass runs before the
  # owner/name passes below (same as before this change) — a full-slug
  # match consumes the "/"-joined pair before the split forms get a chance
  # to see the now-already-rewritten pieces, so there is no double rewrite.
  local -a full_slugs=(
    "$SOURCE_REPO"
    "autonomous-agent-7/fulcrumaxe"
    "fulcrumaxe/fulcrumaxe"
  )
  # Distinct owner/name literals across those three slugs, deduplicated by
  # hand: "autonomous-agent-7" is the owner of both the legacy and current
  # Discussion-plane slugs; "fulcrumaxe" is the NAME of both the Discussion-
  # plane and code-plane slugs, and is ALSO the code-plane slug's OWNER
  # (fulcrumaxe/fulcrumaxe is self-referential — same string, two roles).
  local -a owners=("${SOURCE_REPO%/*}" "autonomous-agent-7" "fulcrumaxe")
  local -a names=("${SOURCE_REPO#*/}" "fulcrumaxe")

  # Build the whole rewrite as one ';'-joined sed script instead of forking
  # a separate `sed -i` per pattern per file (D#2624): each substitution
  # below is line-local, so running them in this fixed order in a single
  # pass over each line produces the same result as running each one as
  # its own whole-file pass in the same order — there is no interaction
  # between them to preserve or break. Built once, outside the per-file
  # loop, since it does not depend on $f.
  local slug o n expr=""
  for slug in "${full_slugs[@]}"; do
    expr+="s|${slug}|${TARGET_REPO}|g;"
  done
  for o in "${owners[@]}"; do
    expr+="s|owner:\"${o}\"|owner:\"${target_owner}\"|g;"
    expr+="s|owner:\\\\\"${o}\\\\\"|owner:\\\\\"${target_owner}\\\\\"|g;"
    expr+="s|owner: \"${o}\"|owner: \"${target_owner}\"|g;"
  done
  for n in "${names[@]}"; do
    expr+="s|name:\"${n}\"|name:\"${target_name}\"|g;"
    expr+="s|name:\\\\\"${n}\\\\\"|name:\\\\\"${target_name}\\\\\"|g;"
    expr+="s|name: \"${n}\"|name: \"${target_name}\"|g;"
  done

  local f rel
  while IFS= read -r -d '' f; do
    [[ -L "$f" ]] && continue
    rel="${f#$TARGET/}"
    # In the project itself only the files this run installs are rewritten, never a person's own.
    [[ -z "${FX_REWRITE_ONLY:-}" ]] || grep -qxF -- "$rel" "$FX_REWRITE_ONLY" || continue
    # The allowlist names engine-tree paths (scripts/engine-sync/); in layout 2
    # those sit under the engine dir.
    [[ -n "$ENGINE_REL" ]] && rel="${rel#"$ENGINE_REL"/}"
    _engine_identity_allowlisted "$rel" && continue
    grep -Iq . "$f" 2>/dev/null || continue  # skip binaries
    pc_sed_i "$expr" "$f"
  done < <(find "$dir" -type f -name "$name_glob" -print0 2>/dev/null)
}

# rewrite_engine_paths <dir>: layout 2 only, for the preflight's staging folder
# of engine copies (card_paths.py, as engine_card_paths does at install). Never
# call it on a folder of the project.
rewrite_engine_paths() {
  local dir="$1"
  local -a files=()
  [[ -d "$dir" ]] || return 0
  mapfile -d '' files < <(find "$dir" -type f -name 'fx-*.md' -print0 2>/dev/null)
  [[ ${#files[@]} -eq 0 ]] || python3 -I "$SCRIPT_DIR/card_paths.py" "$REPO_ROOT" "$ENGINE_REL" "${files[@]}"
}

echo "Bootstrapping autonomous loop into: $TARGET"
[[ "$DRY_RUN" == "true" ]] && echo "(dry-run mode — no files written)"

# Resolve BOOTSTRAP_PATHS and RSYNC_EXCLUDES. Two sources, tried in order:
#
#   1. open-source/MANIFEST.md + its lib/*.sh helpers — the single source of
#      truth for what this script installs (D#1890 §1.3), read when this
#      script is running from an engine clone that has open-source/
#      alongside it. Unchanged behavior from before this fallback existed.
#      A strict subset of the public export's PATHS block; checked by
#      open-source/checks/bootstrap_subset.py.
#   2. bootstrap-paths.generated, sitting next to this script — read when
#      open-source/ isn't there (an open-source export, or a plugin
#      installed from one: open-source/ is never exported, see
#      MANIFEST.md's own exclusion list). export.sh bakes the same two
#      arrays into this one data file with the explanatory comments
#      stripped, since MANIFEST.md/rsync-excludes.sh's rationale for what
#      the export withholds is itself internal-only and must not ship —
#      only the resolved path/pattern values do.
BOOTSTRAP_PATHS=()
RSYNC_EXCLUDES=()
if [[ -f "$MANIFEST_FILE" && -f "$MANIFEST_PATHS_LIB" && -f "$RSYNC_EXCLUDES_LIB" ]]; then
  # shellcheck source=open-source/lib/manifest_paths.sh
  source "$MANIFEST_PATHS_LIB"
  # shellcheck source=open-source/lib/rsync-excludes.sh
  source "$RSYNC_EXCLUDES_LIB"
  while IFS= read -r line; do
    BOOTSTRAP_PATHS+=("$line")
  done < <(manifest_paths BOOTSTRAP_PATHS "$MANIFEST_FILE")
elif [[ -f "$GENERATED_PATHS_FILE" ]]; then
  # Format: BOOTSTRAP_PATHS entries, one per line, then a bare "===" line,
  # then RSYNC_EXCLUDES patterns (without the --exclude= prefix), one per
  # line. Pure data, no comments -- see export.sh's generation step.
  IN_EXCLUDES=false
  while IFS= read -r line; do
    if [[ "$line" == "===" ]]; then
      IN_EXCLUDES=true
      continue
    fi
    if [[ "$IN_EXCLUDES" == "true" ]]; then
      RSYNC_EXCLUDES+=("--exclude=$line")
    else
      BOOTSTRAP_PATHS+=("$line")
    fi
  done < "$GENERATED_PATHS_FILE"
fi

if [[ "${#BOOTSTRAP_PATHS[@]}" -eq 0 ]]; then
  echo "ERROR: could not resolve BOOTSTRAP_PATHS from either source:" >&2
  echo "         $MANIFEST_FILE (+ open-source/lib/*.sh) -- engine clone, or" >&2
  echo "         $GENERATED_PATHS_FILE -- open-source export / installed plugin" >&2
  echo "       Neither is present and populated in this tree. Refusing to install an empty payload." >&2
  exit 1
fi

# Symmetric with the BOOTSTRAP_PATHS check above: a GENERATED_PATHS_FILE
# truncated before its "===" marker would leave every line read as a
# BOOTSTRAP_PATHS entry and RSYNC_EXCLUDES silently empty -- the
# defense-in-depth rsync layer (*.env*, node_modules/, .venv/, and the
# rest) disappearing with no error, not a loud one.
if [[ "${#RSYNC_EXCLUDES[@]}" -eq 0 ]]; then
  echo "ERROR: could not resolve RSYNC_EXCLUDES from either source:" >&2
  echo "         $MANIFEST_FILE (+ open-source/lib/*.sh) -- engine clone, or" >&2
  echo "         $GENERATED_PATHS_FILE -- open-source export / installed plugin" >&2
  echo "       Neither is present and populated in this tree. Refusing to rsync with no excludes." >&2
  exit 1
fi

# Excludes applied only to the scripts/ entry (rationale at the install site
# in step 2). One list, used by the install and by the clash preflight.
SCRIPTS_EXTRA_EXCLUDES=(
  --exclude='start-dashboard.sh'
  --exclude='memory-triage/'
  --exclude='/coldstart-unified.sh'
)

# memory_is_tier_transferable <file> — true iff <file>'s YAML FRONTMATTER
# (the region between the first "---" line and the second one) carries a
# `tier: transferable` line. Fix for a fix-round finding (D#2598): a bare
# `grep -q '^tier: transferable$' "$f"` matches that string ANYWHERE in the
# file, including a memory's own BODY prose (e.g. a note that quotes or
# discusses another file's tier value) — that would ship a
# hardwire-candidate/tier:project file whose body happens to mention
# "tier: transferable" as an aside. Extracting just the frontmatter block
# first (awk counts "---" delimiters; the region between the 1st and 2nd is
# frontmatter) and grepping only that closes the gap.
memory_is_tier_transferable() {
  local f="$1"
  awk '/^---$/{n++; next} n==1' "$f" 2>/dev/null | grep -q '^tier: transferable$'
}

# ---------------------------------------------------------------------------
# Clash preflight (safe-installer A1). Runs before ANY write to $TARGET.
#
# A "clash" is a path this install would REPLACE in the target: a file that
# already exists there with different content from what the install would
# leave in its place (the engine's copy after the identifier rewrite, so a
# repo that already carries this install is not flagged against itself).
# Paths the install only creates, skips when present (requirements.txt,
# .mcp.json, CLAUDE.md, an existing .claude/agents file without --force) or
# merges (settings.json, .gitignore) are not clashes.
#
#   no clashes          install proceeds exactly as before
#   clashes             exit 3 (PREFLIGHT_CLASH_EXIT), every path listed on
#                       stderr, nothing written
#   clashes + --adopt   the engine's files take over the listed paths; the
#                       user's originals are saved first under
#                       .autonomous-team/adopted-originals/<path>
#   --dry-run           prints the same plan and the same clashes, writes
#                       nothing, and exits 3 when a real run would
#   already installed   this is an update only when BOTH signals hold:
#                       .autonomous-team/engine-install.json parses as JSON with
#                       a non-empty engine_commit (or, when that is null on a
#                       tarball install, a non-empty engine_version), AND CLAUDE.md has the Team
#                       Lead start marker on a line of its own. The engine's
#                       earlier files differ from the new ones by design and
#                       cannot yet be told apart from a user's, so they do not
#                       stop the run, but every one that would be replaced is
#                       saved to adopted-originals/ first. Ownership tracking
#                       (a file manifest) is a separate change.
#   in the way          a directory where the engine puts a file, or a file
#                       where it needs a directory, is refused outright (exit 3,
#                       even with --adopt) before anything is written.
# ---------------------------------------------------------------------------
PREFLIGHT_CLASH_EXIT=3
MANIFEST_REL=".autonomous-team/engine-files.json"
PF_TMP="$(mktemp -d)"
trap 'rm -rf "$PF_TMP" ${MIG_TMP:+"$MIG_TMP"}' EXIT
PF_PAYLOAD_FILE="$PF_TMP/payload.txt"   # every path this run writes, one per line
PF_CREATED_FILE="$PF_TMP/created.txt"   # create-if-absent files this run really created
PF_KEPT_FILE="$PF_TMP/kept.txt"         # agent files left alone (the user's differing copy)
: > "$PF_PAYLOAD_FILE"; : > "$PF_CREATED_FILE"; : > "$PF_KEPT_FILE"
FX_REWRITE_ONLY=""                      # set: the identifier rewrite touches only these paths
MF_STATE="none"                         # none | valid | corrupt
MF_TSV="$PF_TMP/manifest.tsv"           # path<TAB>sha256 of the recorded manifest, when valid
: > "$MF_TSV"
# Originals are saved to a directory made for this run and never reused, so a
# second update cannot overwrite what the first one saved.
PF_BACKUP_REL=".autonomous-team/adopted-originals/$(date -u +%Y%m%dT%H%M%SZ)-$$"
PF_AGENT_REPLACE=()                     # owned, unchanged agent files that are replaced without --force
# The engine rewrites its own sections and PROTOCOL.md on every run. A person may have
# written there, so whatever a run changes is saved first and named.
fx_keep_replaced() { # <file under the target> <copy of it from before the write> [what changed]
  [[ -f "$2" ]] && ! cmp -s "$2" "$TARGET/$1" || return 0
  mkdir -p "$TARGET/$PF_BACKUP_REL/$(dirname "$1")"
  cp -p "$2" "$TARGET/$PF_BACKUP_REL/$1" # the saved copy has the original's rights: it can hold keys
  local what="the engine's text in it changed. The file as it was, with any edit of yours, is saved in"
  echo "$1: ${3:-$what} $PF_BACKUP_REL/$1"
}
PF_OWNED=()
PF_CHANGED=()
PF_FOREIGN=()
PF_CAND_SRC=()
PF_CAND_REL=()
PF_NEW=0
PF_SAME=0
PF_CLASHES=()
PF_BLOCKERS=()
FX_KEPT_LINKS=()                        # the engine's own links the preflight let through
PF_IS_UPDATE=false

# _pf_payload <installed-rel> [<engine-source-rel>] — the source path (relative
# to the engine tree) defaults to the installed path.
_pf_payload() { fx_dest "$1"; printf '%s\t%s\n' "$FX_D" "${2:-$1}" >> "$PF_PAYLOAD_FILE"; }
# Engine-tree-relative form of loop-bootstrap/ (for the hand-placed files).
LB_REL="${SCRIPT_DIR#"$REPO_ROOT"/}"

_sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

# _mf_sha <rel> — the sha256 the manifest records for <rel>, or nothing.
_mf_sha() { awk -F'\t' -v p="$1" '$1==p{print $2; exit}' "$MF_TSV"; }

# _pf_in_list <needle> <items...> — exact-match membership test.
_pf_in_list() { local n="$1" x; shift; for x in "$@"; do [[ "$x" == "$n" ]] && return 0; done; return 1; }

# Read and validate the ownership manifest. All-or-nothing: any malformed entry
# makes the whole file corrupt, and a corrupt manifest is treated as no
# manifest (the A1 rules apply) -- it never widens what the engine may touch.
load_manifest() {
  local mf="$TARGET/$MANIFEST_REL" reason
  [[ -e "$mf" || -L "$mf" ]] || return 0
  if reason="$(python3 - "$mf" "$MF_TSV" <<'MF_LOAD_PY' 2>&1
import json, os, re, sys
src, out = sys.argv[1:3]
def bad(msg):
    print(msg); sys.exit(1)
if os.path.islink(src) or not os.path.isfile(src):
    bad("not a regular file")
try:
    d = json.load(open(src))
except Exception:
    bad("not valid JSON")
if not isinstance(d, dict) or d.get("schema") != 1 or not isinstance(d.get("files"), list):
    bad("unexpected shape (need schema 1 and a files list)")
seen, rows = set(), []
for e in d["files"]:
    if not isinstance(e, dict) or not isinstance(e.get("path"), str) or not isinstance(e.get("sha256"), str):
        bad("an entry is not {path, sha256}")
    pth, sha = e["path"], e["sha256"]
    parts = pth.split("/")
    if (not pth or pth.startswith("/") or "\\" in pth or "\t" in pth or "\n" in pth
            or any(x in ("", ".", "..") for x in parts) or pth == ".autonomous-team/engine-files.json"):
        bad("an entry has an unsafe path")
    if not re.fullmatch(r"[0-9a-f]{64}", sha):
        bad("an entry has a malformed sha256")
    if pth in seen:
        bad("a path is listed twice")
    src, ssha = e.get("source", ""), e.get("source_sha256", "")
    if src != "" or ssha != "":
        sp = src.split("/") if isinstance(src, str) else [""]
        if (not isinstance(src, str) or src.startswith("/") or "\\" in src or "\t" in src or "\n" in src
                or any(x in ("", ".", "..") for x in sp)
                or not isinstance(ssha, str) or not re.fullmatch(r"[0-9a-f]{64}", ssha)):
            bad("an entry has a malformed source")
    seen.add(pth); rows.append((pth, sha, src, ssha))
if not rows:
    bad("no entries")
with open(out, "w") as f:
    for pth, sha, src, ssha in rows:
        f.write(f"{pth}\t{sha}\t{src}\t{ssha}\n")
MF_LOAD_PY
)"; then
    MF_STATE="valid"
  else
    MF_STATE="corrupt"
    : > "$MF_TSV"
    echo "WARNING: $MANIFEST_REL is unusable ($reason); ignoring it and using the install-clash rules instead." >&2
  fi
}

# _pf_blocked <rel> — records and returns 0 when the target has the wrong kind
# of thing at <rel>: a file standing where the engine needs a directory, or a
# directory standing where it puts a file. --adopt cannot override these.
_pf_blocked() {
  local rel="$1" anc="$1"
  # Parameter expansion, not dirname: this runs once per payload file and a
  # fork each made the preflight the slowest part of an install.
  while [[ "$anc" == */* ]]; do
    anc="${anc%/*}"
    if [[ -e "$TARGET/$anc" || -L "$TARGET/$anc" ]] && [[ ! -d "$TARGET/$anc" ]]; then
      PF_BLOCKERS+=("$anc (a file; the engine needs a directory here)")
      return 0
    fi
  done
  if [[ -d "$TARGET/$rel" && ! -L "$TARGET/$rel" ]]; then
    PF_BLOCKERS+=("$rel (a directory; the engine puts a file here)")
    return 0
  fi
  return 1
}

_pf_candidate() {
  local src="$1" rel
  fx_dest "$2"; rel="$FX_D"
  _pf_blocked "$rel" && return 0
  if [[ ! -e "$TARGET/$rel" && ! -L "$TARGET/$rel" ]]; then
    PF_NEW=$((PF_NEW + 1))
  elif [[ -f "$TARGET/$rel" && ! -L "$TARGET/$rel" ]] && cmp -s "$src" "$TARGET/$rel"; then
    PF_SAME=$((PF_SAME + 1))
  else
    PF_CAND_SRC+=("$src")
    PF_CAND_REL+=("$rel")
  fi
}

preflight_scan() {
  local entry glob_dir src_dir f rel d i n stage rs_out rs_all nb empty_dir dest_entry
  local -a extra
  for entry in "${BOOTSTRAP_PATHS[@]}"; do
    case "$entry" in
      */\*.md)
        glob_dir="${entry%/*.md}"
        src_dir="$REPO_ROOT/$glob_dir"
        [[ -d "$src_dir" ]] || continue
        for f in "$src_dir"/*.md; do
          [[ -f "$f" ]] || continue
          _pf_payload "$glob_dir/$(basename "$f")"
          # an existing agent file is kept unless --force, so it is not replaced
          # -- except one the manifest says the engine installed and the user has
          # not touched since: that one is the engine's to update.
          fx_dest "$glob_dir/$(basename "$f")"
          if [[ "$glob_dir" == ".claude/agents" && "$FORCE" != "true" && -f "$TARGET/$FX_D" ]]; then
            rel="$FX_D"
            if [[ "$MF_STATE" == "valid" && ! -L "$TARGET/$rel" && "$(_mf_sha "$rel")" == "$(_sha256_of "$TARGET/$rel")" ]]; then
              PF_AGENT_REPLACE+=("$rel")
            else
              continue
            fi
          fi
          _pf_candidate "$f" "$glob_dir/$(basename "$f")"
        done
        ;;
      */)
        [[ -d "$REPO_ROOT/$entry" ]] || continue
        extra=()
        [[ "$entry" == "scripts/" ]] && extra=("${SCRIPTS_EXTRA_EXCLUDES[@]}")
        # rsync lists the files it would transfer (absent or different), with
        # the same excludes the install uses; identical files never appear.
        fx_dest "$entry"; dest_entry="$FX_D"
        if [[ -e "$TARGET/$dest_entry" || -L "$TARGET/$dest_entry" ]] && [[ ! -d "$TARGET/$dest_entry" ]]; then
          PF_BLOCKERS+=("${dest_entry%/} (a file; the engine needs a directory here)")
          continue
        fi
        # First, every path the install would write, against an empty tree, so
        # a wrong-kind path is found even when rsync cannot scan past it.
        nb=${#PF_BLOCKERS[@]}
        empty_dir="$(mktemp -d)"
        rs_all="$(rsync -rln --out-format='%n' "${RSYNC_EXCLUDES[@]}" "${extra[@]}" "$REPO_ROOT/$entry" "$empty_dir/")" || {
          rm -rf "$empty_dir"
          echo "ERROR: preflight could not list $entry (rsync failed, see above). Nothing was written." >&2
          exit 1
        }
        rm -rf "$empty_dir"
        while IFS= read -r rel; do
          [[ -z "$rel" || "$rel" == */ ]] && continue
          _pf_payload "$entry$rel"
          fx_dest "$entry$rel"; _pf_blocked "$FX_D" || true
        done <<< "$rs_all"
        [[ "${#PF_BLOCKERS[@]}" -gt "$nb" ]] && continue
        rs_out="$(rsync -rlcn --out-format='%n' "${RSYNC_EXCLUDES[@]}" "${extra[@]}" "$REPO_ROOT/$entry" "$TARGET/$dest_entry")" || {
          echo "ERROR: preflight could not scan $entry against $TARGET (rsync failed, see above). Nothing was written." >&2
          exit 1
        }
        while IFS= read -r rel; do
          [[ -z "$rel" || "$rel" == */ ]] && continue
          _pf_candidate "$REPO_ROOT/$entry$rel" "$entry$rel"
        done <<< "$rs_out"
        ;;
      *)
        [[ "$entry" == "requirements.txt" ]] && continue
        if [[ -f "$REPO_ROOT/$entry" ]]; then
          _pf_payload "$entry"
          _pf_candidate "$REPO_ROOT/$entry" "$entry"
        fi
        ;;
    esac
  done
  # Hand-placed files (steps 3, 4 and 4b) and the tier:transferable memories.
  for f in "$SCRIPT_DIR/scripts/start-dashboard.sh" "$SCRIPT_DIR/scripts/generate-initial-plan.py" "$SCRIPT_DIR/scripts/setup-deps.sh"; do
    if [[ -f "$f" ]]; then
      _pf_payload "scripts/$(basename "$f")" "$LB_REL/scripts/$(basename "$f")"
      _pf_candidate "$f" "scripts/$(basename "$f")"
    fi
  done

  if [[ -f "$SCRIPT_DIR/templates/PLAN-template.md" ]]; then
    _pf_payload "fx_engine/spawn_templates/PLAN-template.md" "$LB_REL/templates/PLAN-template.md"
    _pf_candidate "$SCRIPT_DIR/templates/PLAN-template.md" "fx_engine/spawn_templates/PLAN-template.md"
  fi
  if [[ -d "$REPO_ROOT/scripts/memory-triage" ]]; then
    for f in "$REPO_ROOT/scripts/memory-triage"/*.md; do
      [[ -f "$f" && "$(basename "$f")" != "MEMORY.md" ]] || continue
      memory_is_tier_transferable "$f" || continue
      _pf_payload "$MEMORY_SEED_REL/$(basename "$f")" "scripts/memory-triage/$(basename "$f")"
      _pf_candidate "$f" "$MEMORY_SEED_REL/$(basename "$f")"
    done
  fi

  # The engine's dependency list, where this run writes it: a changed copy is saved and
  # named like any other file, and one the engine never wrote stops the run.
  local req="$SCRIPT_DIR/templates/requirements.txt.template"
  if [[ -f "$req" ]]; then
    if [[ "$LAYOUT" == "2" ]]; then
      _pf_candidate "$req" "requirements.txt"
    # A link there is not a changed file: root_files_precheck refuses it (exit 4).
    elif [[ -f "$TARGET/requirements.txt" && ! -L "$TARGET/requirements-fulcrumaxe.txt" ]] && ! cmp -s "$req" "$TARGET/requirements.txt"; then
      _pf_candidate "$req" "requirements-fulcrumaxe.txt"
    fi
  fi

  # Each candidate differs from the raw engine file. The install rewrites the
  # repo identifier after copying, so compare against the rewritten copy.
  n=${#PF_CAND_REL[@]}
  [[ "$n" -eq 0 ]] && return 0
  stage="$(mktemp -d)"
  for ((i = 0; i < n; i++)); do
    mkdir -p "$stage/$(dirname "${PF_CAND_REL[$i]}")"
    cp -P "${PF_CAND_SRC[$i]}" "$stage/${PF_CAND_REL[$i]}"
    chmod u+w "$stage/${PF_CAND_REL[$i]}" 2>/dev/null || true
  done
  (
    TARGET="$stage"
    for d in fx_engine scripts hooks .claude/agents .claude/commands; do
      fx_dest "$d/"
      if [[ "$LAYOUT" == "2" && "$d" == .claude/* ]]; then
        rewrite_tree_identifiers "$stage/$d" 'fx-*.md'
        rewrite_engine_paths "$stage/$d"
      else
        rewrite_tree_identifiers "$stage/${FX_D%/}"
      fi
    done
  )
  for ((i = 0; i < n; i++)); do
    rel="${PF_CAND_REL[$i]}"
    if [[ -f "$TARGET/$rel" && ! -L "$TARGET/$rel" ]] && cmp -s "$stage/$rel" "$TARGET/$rel"; then
      PF_SAME=$((PF_SAME + 1))
    else
      PF_CLASHES+=("$rel")
    fi
  done
  rm -rf "$stage"
}

# True only for a repo that really carries an earlier install: a parseable
# engine-install.json with a non-empty engine_commit (or, for a tarball install
# that recorded no commit, a non-empty engine_version), and the Team Lead start
# marker alone on a line of CLAUDE.md. Prose that mentions the marker, an empty
# {} or leftovers from a removed engine do not qualify.
_pf_is_update() {
  local j="$TARGET/.autonomous-team/engine-install.json"
  [[ -f "$j" && -f "$TARGET/CLAUDE.md" ]] || return 1
  python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
ok = lambda v: isinstance(v, str) and bool(v.strip())
# A tarball install has no .git, so its commit is null; its version still proves it.
sys.exit(0 if isinstance(d, dict) and (ok(d.get("engine_commit")) or ok(d.get("engine_version"))) else 1)
' "$j" 2>/dev/null || return 1
  grep -qxF "$TL_START_MARKER" "$TARGET/CLAUDE.md"
}

load_manifest
preflight_scan
if _pf_is_update; then
  PF_IS_UPDATE=true
fi
# An install that still counted its agents in the home folder: the new count starts empty.
if [[ -f "$TARGET/.fulcrumaxe/engine/scripts/pre-spawn-check.sh" && ! -f "$TARGET/.fulcrumaxe/engine/fx_engine/state_owner.py" ]]; then
  echo "NOTE: agents started before this update are no longer counted against the cap on agents at once, which is now counted per project. Let running agents finish before starting more."
fi
# One entry per path (a hand-placed script and the rsync tree can name the same one).
if [[ "${#PF_CLASHES[@]}" -gt 0 ]]; then
  mapfile -t PF_CLASHES < <(printf '%s\n' "${PF_CLASHES[@]}" | LC_ALL=C sort -u)
fi
if [[ "${#PF_BLOCKERS[@]}" -gt 0 ]]; then
  mapfile -t PF_BLOCKERS < <(printf '%s\n' "${PF_BLOCKERS[@]}" | LC_ALL=C sort -u)
fi

# Ownership: with a valid manifest, every file that would be replaced is one of
#   owned    recorded, unchanged since install   -> the engine's, updated
#   changed  recorded, user edited it since      -> original saved, reported, replaced
#   foreign  not recorded                        -> the user's; refused unless --adopt
if [[ "$MF_STATE" == "valid" && "${#PF_CLASHES[@]}" -gt 0 ]]; then
  for rel in "${PF_CLASHES[@]}"; do
    mf_sha="$(_mf_sha "$rel")"
    if [[ -z "$mf_sha" ]]; then
      PF_FOREIGN+=("$rel")
    elif [[ ! -L "$TARGET/$rel" && "$mf_sha" == "$(_sha256_of "$TARGET/$rel")" ]]; then
      PF_OWNED+=("$rel")
    else
      PF_CHANGED+=("$rel")
    fi
  done
fi

echo ""
echo "==> preflight: checking the payload against $TARGET"
echo "    ownership manifest: $MF_STATE$([[ "$MF_STATE" == "valid" ]] && echo " ($(wc -l < "$MF_TSV" | tr -d ' ') files recorded)")"
echo "    ${PF_NEW} new file(s) would be created, ${PF_SAME} already match, ${#PF_CLASHES[@]} existing file(s) would be replaced"
if [[ "${#PF_CLASHES[@]}" -gt 0 ]]; then
  if [[ "$PF_IS_UPDATE" == "true" ]]; then
    echo "    this repo already carries an install: the files below are updates, not clashes"
  fi
  printf '%s\n' "${PF_CLASHES[@]}" | LC_ALL=C sort | sed 's|^|    replaced: |'
  if [[ "$MF_STATE" == "valid" ]]; then
    echo "    ownership: ${#PF_OWNED[@]} installed by the engine and unchanged, ${#PF_CHANGED[@]} installed by the engine but changed since, ${#PF_FOREIGN[@]} not installed by the engine"
    [[ "${#PF_CHANGED[@]}" -gt 0 ]] && printf '%s\n' "${PF_CHANGED[@]}" | LC_ALL=C sort | sed 's|^|    changed-by-you: |'
    [[ "${#PF_FOREIGN[@]}" -gt 0 ]] && printf '%s\n' "${PF_FOREIGN[@]}" | LC_ALL=C sort | sed 's|^|    not-engine-owned: |'
  fi
fi

if [[ "${#PF_BLOCKERS[@]}" -gt 0 ]]; then
  {
    echo "ERROR: ${#PF_BLOCKERS[@]} path(s) in $TARGET are the wrong kind for this install, and --adopt does not override that:"
    printf '%s\n' "${PF_BLOCKERS[@]}" | sed 's|^|  |'
    echo "Nothing was written. Move or rename them and run again."
  } >&2
  exit "$PREFLIGHT_CLASH_EXIT"
fi

if [[ "$MF_STATE" == "valid" && "${#PF_FOREIGN[@]}" -gt 0 && "$ADOPT" != "true" ]]; then
  {
    echo "ERROR: ${#PF_FOREIGN[@]} file(s) in $TARGET were not installed by the engine (they are not in $MANIFEST_REL) and differ from the engine's copy:"
    printf '%s\n' "${PF_FOREIGN[@]}" | LC_ALL=C sort | sed 's|^|  |'
    echo "Nothing was written. Move or rename these files, or re-run with --adopt to let the engine's files"
    echo "take over these paths (your originals are saved under .autonomous-team/adopted-originals/ first)."
  } >&2
  exit "$PREFLIGHT_CLASH_EXIT"
fi

if [[ "$MF_STATE" != "valid" && "${#PF_CLASHES[@]}" -gt 0 && "$PF_IS_UPDATE" != "true" && "$ADOPT" != "true" ]]; then
  {
    echo "ERROR: ${#PF_CLASHES[@]} file(s) in $TARGET already exist with different content and would be overwritten by this install:"
    printf '%s\n' "${PF_CLASHES[@]}" | LC_ALL=C sort | sed 's|^|  |'
    echo "Nothing was written. Move or rename these files, or re-run with --adopt to let the engine's files"
    echo "take over these paths (your originals are saved under .autonomous-team/adopted-originals/ first,"
    echo "and 'cp -a .autonomous-team/adopted-originals/<run>/. .' puts them back; each run saves to its own directory)."
  } >&2
  exit "$PREFLIGHT_CLASH_EXIT"
fi

# ---------------------------------------------------------------------------
# Root-file rules (safe-installer A3). The helper is loop-bootstrap/root_files.py.
#   CLAUDE.md, .gitignore   the engine's text lives between marker lines and is
#                           replaced there on every run; text outside is never
#                           touched. A missing, extra or misordered marker
#                           refuses the run (exit 4, nothing written).
#   .mcp.json               servers are merged in by name, never overwritten;
#                           invalid JSON refuses the run (exit 4).
#   requirements            an existing requirements.txt is never touched; the
#                           engine's list goes to requirements-fulcrumaxe.txt.
# ---------------------------------------------------------------------------
ROOT_FILES_PY="$SCRIPT_DIR/root_files.py"
ROOT_FILES_EXIT=4
GI_START_MARKER="# >>> AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_START >>>"
GI_END_MARKER="# <<< AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE_END <<<"
export FX_BOOTSTRAP_DIR="$SCRIPT_DIR"
export FX_TARGET_ROOT="$TARGET"

root_files_precheck() {
  local rc=0
  python3 "$ROOT_FILES_PY" block-check "$TARGET/CLAUDE.md" "$TL_START_MARKER" "$TL_END_MARKER" || rc=$?
  [[ $rc -eq 0 ]] && { python3 "$ROOT_FILES_PY" block-check "$TARGET/.gitignore" "$GI_START_MARKER" "$GI_END_MARKER" || rc=$?; }
  [[ $rc -eq 0 ]] && { python3 "$ROOT_FILES_PY" mcp-check "$TARGET/.mcp.json" || rc=$?; }
  [[ $rc -eq 0 ]] && { python3 "$ROOT_FILES_PY" json-check "$TARGET/.claude/settings.json" || rc=$?; }
  # Never write through a link: these are all paths the installer writes or merges.
  [[ $rc -eq 0 ]] && { python3 "$ROOT_FILES_PY" path-check "$TARGET" requirements.txt requirements-fulcrumaxe.txt .claude/settings.json || rc=$?; }
  # Originals are saved under .autonomous-team/adopted-originals/<run>/ before they are
  # replaced: never through a link, never onto an existing file (checked before any write).
  if [[ $rc -eq 0 && "$DRY_RUN" != "true" && ( "${#PF_CLASHES[@]}" -gt 0 || "$MF_STATE" == "corrupt" ) ]]; then
    local bk_paths=("${PF_CLASHES[@]}")
    [[ "$MF_STATE" == "corrupt" ]] && bk_paths+=("$MANIFEST_REL")
    python3 "$ROOT_FILES_PY" backup-check "$TARGET" "$PF_BACKUP_REL" "${bk_paths[@]}" || rc=$?
  fi
  if [[ $rc -ne 0 ]]; then
    echo "Refusing to install: a root file is not in a state the installer can safely edit (nothing written)." >&2
    exit "$ROOT_FILES_EXIT"
  fi
}
root_files_precheck

# ---------------------------------------------------------------------------
# Stage-then-commit (safe-installer A4). Everything below that writes to
# $TARGET writes to a private copy of it instead (the "stage"). The import
# smoke test (step 22) runs against the stage, and only if it passes are the
# changed files moved into the real target (fx_commit_stage). A failure at
# any point before that, including an uncaught `set -e` exit, leaves the real
# target as it was. The commit itself is journaled: if it is interrupted
# (error, INT, TERM, HUP) every file it replaced or created is put back or
# removed again. SIGKILL and power loss cannot be caught; each file is moved
# in with a same-directory rename so none is ever half-written.
# Every refusal (A1 clashes, A2 ownership, A3 root-file checks, the link scan
# below) runs against the real target before the stage exists. The saved
# originals and the manifest are written into the stage like everything else.
# ---------------------------------------------------------------------------
FX_REAL_TARGET="$TARGET"
FX_STAGE_BASE=""
FX_COMMITTING=false
FX_COMMIT_DONE=false
FX_JOURNAL_REPLACED=()
FX_JOURNAL_CREATED=()
FX_JOURNAL_DIRS=()
FX_PENDING_TMP=""
# Directories the install never writes and that can be huge: not copied.
FX_STAGE_EXCLUDES=(--exclude=/.git --exclude=node_modules --exclude=__pycache__
  --exclude=.venv --exclude=/venv --exclude=/dist --exclude=/build
  --exclude=/.next --exclude=/target)

# fx_clone <src> <dst-prefix>: copy <src> (a file or a symlink, kept as a link)
# to a brand-new name <dst-prefix>.XXXXXX and set FX_CLONE to it. The name is
# made with mktemp (O_EXCL for files; `ln -s` refuses an existing name for
# links), so a link planted at a guessable name is never followed.
fx_clone() {
  if [[ -L "$1" ]]; then
    FX_CLONE="$(mktemp -u "$2.XXXXXX")" || return 1
    FX_PENDING_TMP="$FX_CLONE"
    ln -s "$(readlink "$1")" "$FX_CLONE"
  else
    FX_CLONE="$(mktemp "$2.XXXXXX")" || return 1
    FX_PENDING_TMP="$FX_CLONE"
    cp -p "$1" "$FX_CLONE"
  fi
}

fx_rollback_commit() {
  local rel i
  [[ -n "$FX_PENDING_TMP" ]] && rm -f "$FX_PENDING_TMP"
  for rel in ${FX_JOURNAL_REPLACED[@]+"${FX_JOURNAL_REPLACED[@]}"}; do
    if fx_clone "$FX_STAGE_BASE/backup/$rel" "$FX_REAL_TARGET/$rel.fx-undo"; then
      mv -f "$FX_CLONE" "$FX_REAL_TARGET/$rel"
      FX_PENDING_TMP=""
    fi
  done
  for rel in ${FX_JOURNAL_CREATED[@]+"${FX_JOURNAL_CREATED[@]}"}; do
    rm -f "$FX_REAL_TARGET/$rel"
  done
  for ((i = ${#FX_JOURNAL_DIRS[@]} - 1; i >= 0; i--)); do
    rmdir "$FX_REAL_TARGET/${FX_JOURNAL_DIRS[$i]}" 2>/dev/null || true
  done
  echo "ERROR: install interrupted while writing to $FX_REAL_TARGET; every file it touched was put back." >&2
}

fx_finish() { # EXIT trap: roll back an unfinished commit, then drop the stage
  local rc=$?
  trap - EXIT
  if [[ "$FX_COMMITTING" == "true" && "$FX_COMMIT_DONE" != "true" ]]; then
    fx_rollback_commit
  fi
  [[ -n "$FX_STAGE_BASE" ]] && rm -rf "$FX_STAGE_BASE"
  [[ -n "${PF_TMP:-}" ]] && rm -rf "$PF_TMP"
  [[ -n "${MIG_TMP:-}" ]] && rm -rf "$MIG_TMP"
  exit "$rc"
}

# fx_stage_unchanged <rel>: true when the staged file already equals the real one.
fx_stage_unchanged() {
  local src="$TARGET/$1" dst="$FX_REAL_TARGET/$1"
  if [[ -L "$src" ]]; then
    [[ -L "$dst" && "$(readlink "$src")" == "$(readlink "$dst")" ]]
    return
  fi
  [[ -f "$dst" && ! -L "$dst" ]] || return 1
  cmp -s "$src" "$dst" || return 1
  [[ "$(fx_mode "$src")" == "$(fx_mode "$dst")" ]]
}

# fx_mode <path>: permission bits, GNU or BSD stat.
fx_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

# fx_symlink_preflight: before any stage exists, refuse a target whose payload
# roots are symlinks, or hold links that resolve outside the repo -- the
# install would write through them. Fills PF_BLOCKERS like the A1 preflight.
fx_symlink_preflight() {
  local r l real
  local -a roots=(fx_engine scripts hooks templates .claude .claude/agents
    .claude/commands .claude/projects .autonomous-team)
  local -a link_roots=(fx_engine scripts hooks templates .claude .autonomous-team)
  if [[ "$LAYOUT" == "2" ]]; then
    roots+=(.fulcrumaxe "$ENGINE_REL")
    link_roots+=("$ENGINE_REL")
  fi
  for r in "${roots[@]}"; do
    [[ -L "$TARGET/$r" ]] && PF_BLOCKERS+=("$r (a symlink; the engine will not write through links)")
  done
  for r in CLAUDE.md .gitignore .mcp.json requirements.txt requirements-fulcrumaxe.txt .claude/settings.json; do
    if [[ -L "$TARGET/$r" ]]; then
      real="$(realpath "$TARGET/$r" 2>/dev/null || true)"
      case "$real" in "$TARGET"/*) ;; *) PF_BLOCKERS+=("$r (a symlink that leaves the repo)") ;; esac
    fi
  done
  # Two kinds of link are the engine's own, and the install writes neither: coldstart's
  # links to the project's records, and the interpreter links of the setup's .venv.
  local ours venv=""
  ours="$(PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/../fx_engine/state_owner.py" own-links "$TARGET" ${PREVIEW_OF:+"$PREVIEW_OF"} 2>/dev/null || true)"
  # An installed update-apply.sh from before --preview-of cannot name the project.
  # Its copy is thrown away and never written through a link, so the owner is judged
  # when the update is applied. Every mark that script leaves on a copy must be there.
  [[ -z "$PREVIEW_OF" ]] || FX_PREVIEW_COPY=true
  if [[ -z "$PREVIEW_OF" && "${TARGET##*/}" == mirror && "${FX_SKIP_MEMORY_SEED:-}" == 1 \
        && "${GH_CONFIG_DIR:-}" == */gh-config && "${GH_CONFIG_DIR%/*}" -ef "${TARGET%/*}" \
        && "$(git -C "$TARGET" config --local user.email 2>/dev/null)" == update-preview@localhost ]] \
     && ! git -C "$TARGET" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    FX_PREVIEW_COPY=true
    ours=$'.autonomous-team/state.db\n.autonomous-team/stats.duckdb\n.autonomous-team/audit.jsonl'
    echo "preview copy: whose records the project's links lead to is checked when the update is applied"
  fi
  if [[ "$LAYOUT" == "2" ]]; then
    local v="$TARGET/$ENGINE_REL/.venv"
    [[ -f "$v/pyvenv.cfg" && ! -L "$v" && ! -L "$v/bin" ]] && venv="$v"
  fi
  for r in "${link_roots[@]}"; do
    [[ -d "$TARGET/$r" && ! -L "$TARGET/$r" ]] || continue
    while IFS= read -r l; do
      # A2's own test plants this one on purpose; the manifest writer replaces it.
      [[ "${l#$TARGET/}" == ".autonomous-team/engine-files.json.tmp" ]] && continue
      if grep -qxF -- "${l#$TARGET/}" <<<"$ours" \
         || [[ -n "$venv" && "${l%/*}" == "$venv/bin" && "${l##*/}" == python* ]]; then
        FX_KEPT_LINKS+=("${l#$TARGET/}")  # fx_commit_stage refuses to write there
        continue
      fi
      real="$(realpath -m "$l" 2>/dev/null || realpath "$l" 2>/dev/null || true)"
      case "$real" in "$TARGET"/*) ;; *) PF_BLOCKERS+=("${l#$TARGET/} -> $(readlink "$l") (a symlink that leaves the repo)") ;; esac
    done < <(find "$TARGET/$r" -type l 2>/dev/null)
  done
  if [[ "${#PF_BLOCKERS[@]}" -gt 0 ]]; then
    {
      echo "ERROR: ${#PF_BLOCKERS[@]} path(s) in $TARGET are symlinks the install would write through:"
      printf '%s\n' "${PF_BLOCKERS[@]}" | LC_ALL=C sort -u | sed 's|^|  |'
      echo "Nothing was written. Look at where each one leads before changing it: deleting or replacing"
      echo "a link to records in use cuts a running team off from them."
      case " ${PF_BLOCKERS[*]} " in
        *" .autonomous-team/state.db -> "*|*" .autonomous-team/stats.duckdb -> "*|*" .autonomous-team/audit.jsonl -> "*)
          echo "A link to the records is kept only when the state folder records this project as its owner."
          PYTHONDONTWRITEBYTECODE=1 python3 "$SCRIPT_DIR/../fx_engine/state_owner.py" explain "${PREVIEW_OF:-$TARGET}" || true ;;
      esac
    } >&2
    exit "$PREFLIGHT_CLASH_EXIT"
  fi
}

# fx_strip_stage_links: the stage is a copy, but an absolute link still points at
# the real repo or beyond, and a relative one can leave it. Drop every leaf link
# in the stage that is absolute or resolves outside the repo (relative to where it
# sits in the real target), so nothing the install writes follows one. The real
# link is untouched; if the install writes that path, the commit renames a new
# file over it.
fx_strip_stage_links() {
  local l rel tgt
  while IFS= read -r -d '' l; do
    [[ -d "$l" ]] && continue
    rel="${l#"$TARGET"/}"
    tgt="$(readlink "$l")"
    case "$tgt" in
      /*) rm -f "$l"; continue ;;
    esac
    if ! python3 -c 'import os,sys; r,rel,t=sys.argv[1:4]; p=os.path.normpath(os.path.join(os.path.dirname(os.path.join(r,rel)),t)); sys.exit(0 if p==r or p.startswith(r.rstrip("/")+"/") else 1)' "$FX_REAL_TARGET" "$rel" "$tgt"; then
      rm -f "$l"
    fi
  done < <(find "$TARGET" -type l -print0 2>/dev/null)
}

# fx_stage_space_check: TMPDIR must be outside the target, and have room for
# a copy of it (plus a margin), before anything is staged.
fx_stage_space_check() {
  local tmp="${TMPDIR:-/tmp}" tmp_real need_kb avail_kb bytes
  tmp_real="$(realpath "$tmp" 2>/dev/null || printf '%s' "$tmp")"
  case "$tmp_real/" in
    "$TARGET"/*)
      echo "ERROR: TMPDIR ($tmp_real) is inside the target; point TMPDIR elsewhere. Nothing was written." >&2
      exit 1 ;;
  esac
  bytes="$(rsync -an --stats "${FX_STAGE_EXCLUDES[@]}" "$TARGET/" /nonexistent-fx-dest/ 2>/dev/null \
    | awk -F': ' '/^Total file size/ {gsub(/[^0-9]/, "", $2); print $2}')" || bytes=""
  need_kb=$(( ${bytes:-0} / 1024 + 65536 ))
  avail_kb="$(df -Pk "$tmp_real" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ -n "$avail_kb" && "$avail_kb" -lt "$need_kb" ]]; then
    echo "ERROR: not enough free space in $tmp_real to stage the install (need about $((need_kb / 1024)) MB, have $((avail_kb / 1024)) MB). Set TMPDIR to a bigger disk. Nothing was written." >&2
    exit 1
  fi
}

fx_commit_stage() {
  local rel dir part cur n=0 dst tmp
  local -a parts
  # The links the preflight let through are not in the stage, so a file there now is one
  # this install would put over the link.
  for rel in ${FX_KEPT_LINKS[@]+"${FX_KEPT_LINKS[@]}"}; do
    [[ -e "$TARGET/$rel" || -L "$TARGET/$rel" ]] || continue
    echo "ERROR: this engine version installs a file at $rel, where your project has a link ($rel -> $(readlink "$FX_REAL_TARGET/$rel"))." >&2
    echo "The install does not write over or through that link. Nothing was written." >&2
    exit "$PREFLIGHT_CLASH_EXIT"
  done
  FX_COMMITTING=true
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    fx_stage_unchanged "$rel" && continue
    dst="$FX_REAL_TARGET/$rel"
    dir="$(dirname "$rel")"
    cur=""
    if [[ "$dir" != "." ]]; then
      IFS=/ read -r -a parts <<< "$dir"
      for part in "${parts[@]}"; do
        cur="${cur:+$cur/}$part"
        if [[ ! -e "$FX_REAL_TARGET/$cur" ]]; then
          mkdir "$FX_REAL_TARGET/$cur"
          FX_JOURNAL_DIRS+=("$cur")
        fi
      done
    fi
    if [[ -e "$dst" || -L "$dst" ]]; then
      mkdir -p "$FX_STAGE_BASE/backup/$dir"
      cp -P -p "$dst" "$FX_STAGE_BASE/backup/$rel"
      FX_JOURNAL_REPLACED+=("$rel")
    else
      FX_JOURNAL_CREATED+=("$rel")
    fi
    fx_clone "$TARGET/$rel" "$dst.fx-new"
    tmp="$FX_CLONE"
    mv -f "$tmp" "$dst"
    FX_PENDING_TMP=""
    n=$((n + 1))
  done < <(cd "$TARGET" && find . \( -type f -o -type l \) -print0 | LC_ALL=C sort -z)
  FX_COMMIT_DONE=true
  echo "    committed $n file(s) to $FX_REAL_TARGET"
}

if [[ "$DRY_RUN" != "true" ]]; then
  fx_symlink_preflight
  fx_stage_space_check
  FX_STAGE_BASE="$(mktemp -d "${TMPDIR:-/tmp}/fx-install-stage.XXXXXX")"
  trap fx_finish EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  mkdir -p "$FX_STAGE_BASE/tree"
  rsync -a "${FX_STAGE_EXCLUDES[@]}" "$FX_REAL_TARGET/" "$FX_STAGE_BASE/tree/"
  TARGET="$FX_STAGE_BASE/tree"
  fx_strip_stage_links
  export FX_TARGET_ROOT="$TARGET"
  echo ""
  echo "==> staging the install (nothing is written to $FX_REAL_TARGET until the import check passes)"
fi

if [[ "${#PF_CLASHES[@]}" -gt 0 && ( "$MF_STATE" == "valid" || "$PF_IS_UPDATE" == "true" || "$ADOPT" == "true" ) ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "    [dry-run] would save the originals of the files above under .autonomous-team/adopted-originals/ and replace them"
  else
    mkdir -p "$TARGET/.autonomous-team/adopted-originals"
    # A file still exactly as the engine installed it (the recorded sum says so)
    # holds nothing of anybody's: no copy, so that the copies that matter stand out.
    PF_SAVED=0
    for rel in "${PF_CLASHES[@]}"; do
      ! _pf_in_list "$rel" ${PF_OWNED[@]+"${PF_OWNED[@]}"} || continue
      mkdir -p "$TARGET/$PF_BACKUP_REL/$(dirname "$rel")"
      cp -P "${FX_REAL_TARGET:-$TARGET}/$rel" "$TARGET/$PF_BACKUP_REL/$rel"
      PF_SAVED=$((PF_SAVED + 1))
    done
    if [[ "$PF_SAVED" -gt 0 ]]; then
      echo "    saved $PF_SAVED original file(s) under $PF_BACKUP_REL/"
      echo "    to put them back:  cp -a $PF_BACKUP_REL/. ."
    else
      echo "    all replaced files were unchanged since the engine installed them: no copies needed"
    fi
    if [[ "${#PF_CHANGED[@]}" -gt 0 ]]; then
      echo "    NOTE: ${#PF_CHANGED[@]} file(s) the engine installed earlier had been changed since (listed as changed-by-you above)."
      echo "          The engine's new copies were installed; your versions are in adopted-originals/."
    fi
  fi
fi
# A corrupt manifest is replaced at the end of this run; keep the bad copy.
if [[ "$MF_STATE" == "corrupt" && "$DRY_RUN" != "true" ]]; then
  mkdir -p "$TARGET/$PF_BACKUP_REL/.autonomous-team"
  cp -P "${FX_REAL_TARGET:-$TARGET}/$MANIFEST_REL" "$TARGET/$PF_BACKUP_REL/$MANIFEST_REL" 2>/dev/null || true
fi

# 1. Memories — derived from scripts/memory-triage/ by tier (D#2598), not a
#    hand-maintained loop-bootstrap/memories/ copy (that directory is gone).
#    Only files carrying `tier: transferable` frontmatter ship: a
#    `hardwire-candidate` note describes behavior that has been (or should
#    be) hardwired into the codebase itself rather than left as loose agent
#    guidance, and a hypothetical future `tier: project` note would be
#    internal-only. MEMORY.md (the corpus's own index) and apply-tiers.sh
#    (a one-time migration tool for the *live* memory directory, unrelated
#    to this install path) are triage-corpus tooling, never installed.
#    Read from $REPO_ROOT (the source tree), never from a target copy —
#    scripts/memory-triage/ is deliberately excluded from the bulk scripts/
#    rsync below, so an adopter never gets the raw corpus in their own tree.
echo ""
echo "==> memory seeds (tier:transferable, from scripts/memory-triage/) → $(fx_eng)/$MEMORY_SEED_REL (seeded into $MEMORY_DEST after the install commits)"
MEMORY_TRIAGE_DIR="$REPO_ROOT/scripts/memory-triage"
if [[ ! -d "$MEMORY_TRIAGE_DIR" ]]; then
  echo "warn: source dir missing, skipping: scripts/memory-triage" >&2
else
  shopt -s nullglob
  for f in "$MEMORY_TRIAGE_DIR"/*.md; do
    [[ "$(basename "$f")" == "MEMORY.md" ]] && continue
    memory_is_tier_transferable "$f" || continue
    do_install "$f" "$(fx_eng)/$MEMORY_SEED_REL"
  done
  shopt -u nullglob
fi

# 2. BOOTSTRAP_PATHS-derived paths: fx_engine/, scripts/, hooks/, schemas/,
#    .claude/agents/*.md, .claude/commands/*.md, requirements.txt.
for entry in "${BOOTSTRAP_PATHS[@]}"; do
  case "$entry" in
    */\*.md)
      glob_dir="${entry%/*.md}"
      src_dir="$REPO_ROOT/$glob_dir"
      dest_dir="$TARGET/$glob_dir"
      echo ""
      echo "==> $glob_dir → $dest_dir"
      if [[ ! -d "$src_dir" ]]; then
        echo "warn: source dir missing, skipping: $glob_dir" >&2
        continue
      fi
      if [[ "$DRY_RUN" == "true" ]]; then
        echo "[dry-run] would copy $glob_dir/*.md → $dest_dir/"
        continue
      fi
      mkdir -p "$dest_dir"
      shopt -s nullglob
      for f in "$src_dir"/*.md; do
        if [[ "$glob_dir" == ".claude/agents" ]]; then
          do_install_agent "$f" "$dest_dir"
        else
          do_install "$f" "$dest_dir" "$(fx_payload_name "$f")"
        fi
      done
      shopt -u nullglob
      ;;
    */)
      fx_dest "$entry"; dest_entry="$FX_D"
      echo ""
      echo "==> $entry → $TARGET/$dest_entry"
      case "$entry" in
        scripts/)
          # scripts/ carries things that must NOT come from the live
          # tree wholesale:
          #   - scripts/start-dashboard.sh, the one remaining deliberate
          #     project-agnostic variant (it has its own install step below,
          #     from loop-bootstrap/ — a live rsync here would silently
          #     overwrite it with this repo's own hardcoded-identity copy,
          #     the exact bug D#1889 exists because of). start-the-day.sh
          #     and merge-and-hook.sh were audited off this list in D#2598 —
          #     they now ship live, same as the rest of scripts/.
          #   - memory-triage/ itself, which is a curated corpus with
          #     internal tier markers (tier:transferable / hardwire-candidate,
          #     and potentially tier:project) — an adopter has no use for the
          #     raw corpus sitting in their scripts/ tree. Step 1 above reads
          #     it directly from $REPO_ROOT (not from a target copy) and
          #     installs only the tier:transferable subset into $MEMORY_DEST.
          #   - coldstart-unified.sh, which hard-depends on
          #     loop-bootstrap/bootstrap.sh by relative path. loop-bootstrap/
          #     is deliberately not part of BOOTSTRAP_PATHS above (this
          #     script doesn't install itself), so a bootstrapped target
          #     never gets loop-bootstrap/bootstrap.sh alongside a copied
          #     coldstart-unified.sh — the script would ship broken there
          #     (D#2194). The open-source export ships it fine now that
          #     loop-bootstrap/ is itself export-listed; this exclude is
          #     scoped to this consumer only, not open-source/export.sh's
          #     shared open-source/lib/rsync-excludes.sh list.
          rsync_bootstrap_dir "$REPO_ROOT/$entry" "$TARGET/$dest_entry" "${SCRIPTS_EXTRA_EXCLUDES[@]}"
          ;;
        *)
          rsync_bootstrap_dir "$REPO_ROOT/$entry" "$TARGET/$dest_entry"
          ;;
      esac
      ;;
    *)
      # Single file entry. requirements.txt is handled separately, further
      # down, from loop-bootstrap/templates/requirements.txt.template — that
      # template is a deliberately curated, adopter-facing SUBSET of this
      # repo's own CI-driven requirements.txt (which pins internal-only
      # dependencies like the FastAPI strangler-fig stack and structlog that
      # an adopter's minimal install doesn't need). Listing requirements.txt
      # in BOOTSTRAP_PATHS documents that it is, in principle, a subset of
      # what the export ships (checked by bootstrap_subset.py); it does not
      # obligate this script to derive its exact content from the live
      # root file the same way fx_engine/ or scripts/ are derived. See the PR
      # description for the full reasoning.
      if [[ "$entry" == "requirements.txt" ]]; then
        continue
      fi
      echo ""
      fx_dest "$entry"
      echo "==> $entry → $TARGET/$FX_D"
      src_file="$REPO_ROOT/$entry"
      if [[ ! -f "$src_file" ]]; then
        echo "warn: source file missing, skipping: $entry" >&2
        continue
      fi
      if [[ "$DRY_RUN" == "true" ]]; then
        echo "[dry-run] would copy: $entry → $TARGET/$FX_D"
        continue
      fi
      mkdir -p "$(dirname "$TARGET/$FX_D")"
      fx_unlink "$TARGET/$FX_D"
      cp -P "$src_file" "$TARGET/$FX_D"
      chmod u+w "$TARGET/$FX_D"
      ;;
  esac
done

if [[ "${#AGENT_UPSTREAM_UPDATES[@]}" -gt 0 ]]; then
  echo ""
  echo "${#AGENT_UPSTREAM_UPDATES[@]} agent definition(s) have upstream updates you are not receiving:"
  for a in "${AGENT_UPSTREAM_UPDATES[@]}"; do
    echo "    $a"
  done
  echo "  Review:  diff $TARGET/.claude/agents/<file> $REPO_ROOT/.claude/agents/<file>"
  echo "  Accept:  bash loop-bootstrap/bootstrap.sh --force --repo $TARGET_REPO $TARGET"
  echo "           (--force also overwrites any local edits to those files)"
fi

# 3. The one remaining deliberate project-agnostic variant — hand-maintained
#    on purpose, not a stale copy (see the module docstring above and
#    open-source/bootstrap-classification.md). Installed unconditionally,
#    same as before this PR. start-the-day.sh and merge-and-hook.sh used to
#    install from here too; both now ship live via the BOOTSTRAP_PATHS
#    scripts/ entry above (D#2598).
echo ""
echo "==> project-agnostic scripts → $(fx_eng)/scripts"
for f in "$SCRIPT_DIR/scripts/start-dashboard.sh"; do
  [[ -f "$f" ]] || continue
  do_install "$f" "$(fx_eng)/scripts"
  if [[ "$DRY_RUN" != "true" ]]; then
    chmod +x "$(fx_eng)/scripts/$(basename "$f")" 2>/dev/null || true
  fi
done

# 4. Bootstrap-only residue scripts with no live counterpart at all.
echo ""
echo "==> bootstrap-only scripts → $(fx_eng)/scripts"
for f in "$SCRIPT_DIR/scripts/generate-initial-plan.py" "$SCRIPT_DIR/scripts/setup-deps.sh"; do
  [[ -f "$f" ]] || continue
  do_install "$f" "$(fx_eng)/scripts"
  if [[ "$DRY_RUN" != "true" && "$f" == *.sh ]]; then
    chmod +x "$(fx_eng)/scripts/$(basename "$f")" 2>/dev/null || true
  fi
done

# 4b. PLAN-template.md → fx_engine/spawn_templates/ (D#2218).
#     generate-initial-plan.py's load_template() checks
#     fx_engine/spawn_templates/PLAN-template.md as its "installed target"
#     candidate — that comment has existed since the function was written,
#     but nothing ever actually copied the file there. loop-bootstrap/ as a
#     whole is never installed into the target (it's a PATHS carve-out — see
#     open-source/MANIFEST.md's "Carved out relative to PATHS" note), so this
#     template needs its own explicit copy step here, the same as the two
#     residue scripts just above, rather than living inside BOOTSTRAP_PATHS's
#     derived scripts/ tree. Without it, load_template() used to fall back to
#     a minimal inline template missing the placeholder comments render_plan()
#     substitutes into — every Discussion the generator fetched got silently
#     discarded even though the run reported success.
echo ""
echo "==> PLAN-template.md → $(fx_eng)/fx_engine/spawn_templates"
if [[ -f "$SCRIPT_DIR/templates/PLAN-template.md" ]]; then
  do_install "$SCRIPT_DIR/templates/PLAN-template.md" "$(fx_eng)/fx_engine/spawn_templates"
else
  echo "WARNING: $SCRIPT_DIR/templates/PLAN-template.md not found on this checkout — generate-initial-plan.py will hard-fail on the target without it." >&2
fi

# 5. Minimal CLAUDE.md if absent
if [[ ! -f "$TARGET/CLAUDE.md" ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would create: $TARGET/CLAUDE.md (minimal stub)"
  else
    fx_unlink "$TARGET/CLAUDE.md"
    cat > "$TARGET/CLAUDE.md" << 'CLAUDE_STUB'
# CLAUDE.md

This repo uses the autonomous development loop.

## Build Commands

```bash
# Add your project-specific build/test commands here
```

## Architecture

_Describe your project structure here._
CLAUDE_STUB
    echo "Created minimal CLAUDE.md in $TARGET"
  fi
else
  echo "CLAUDE.md already exists in $TARGET — skipping"
fi

# 6. Team Lead protocol: the engine's section of CLAUDE.md, between markers.
#    Replaced on every run (so an update refreshes it); text outside is kept.
TL_PROTOCOL_SRC="$SCRIPT_DIR/team-lead-protocol.md"
if [[ "$LAYOUT" == "2" ]]; then
  # Layout 2: a short section in CLAUDE.md that imports the full protocol, which
  # is written to <engine>/PROTOCOL.md (engine-owned; removed with the engine).
  # In PROTOCOL.md the engine's scripts are named by their layout-2 path.
  TL_SECTION_SRC="$SCRIPT_DIR/claude-section-layout2.md"
  if [[ ! -f "$TL_SECTION_SRC" || ! -f "$TL_PROTOCOL_SRC" ]]; then
    echo "ERROR: loop-bootstrap/claude-section-layout2.md or team-lead-protocol.md is missing; layout 2 cannot be written. Nothing was written to $FX_REAL_TARGET." >&2
    exit 1
  fi
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would write the short Fulcrumaxe section of $TARGET/CLAUDE.md and $ENGINE_REL/PROTOCOL.md"
  else
    TL_BLOCK_TMP="$(mktemp)"
    rm -f "$PF_TMP/CLAUDE.old" "$PF_TMP/PROTOCOL.old"
    [[ ! -f "$TARGET/CLAUDE.md" ]] || cp "$TARGET/CLAUDE.md" "$PF_TMP/CLAUDE.old"
    [[ ! -f "$TARGET/$ENGINE_REL/PROTOCOL.md" ]] || cp "$TARGET/$ENGINE_REL/PROTOCOL.md" "$PF_TMP/PROTOCOL.old"
    sed "s|${SOURCE_REPO}|${TARGET_REPO}|g" "$TL_SECTION_SRC" > "$TL_BLOCK_TMP"
    TL_RESULT="$(python3 "$ROOT_FILES_PY" block-apply "$TARGET/CLAUDE.md" "$TL_START_MARKER" "$TL_END_MARKER" "$TL_BLOCK_TMP")" || { rm -f "$TL_BLOCK_TMP"; exit "$ROOT_FILES_EXIT"; }
    rm -f "$TL_BLOCK_TMP"
    echo "CLAUDE.md Fulcrumaxe section: $TL_RESULT"
    [[ "$TL_RESULT" != replaced ]] || fx_keep_replaced CLAUDE.md "$PF_TMP/CLAUDE.old"
    mkdir -p "$TARGET/$ENGINE_REL"
    fx_unlink "$TARGET/$ENGINE_REL/PROTOCOL.md"
    # Drop the legacy marker lines, then name the engine's paths in layout 2.
    grep -v 'LOOP_BOOTSTRAP_TEAM_LEAD_PROTOCOL_\(START\|END\)' "$TL_PROTOCOL_SRC" \
      | sed -e "s|${SOURCE_REPO}|${TARGET_REPO}|g" \
            -e "s|bash scripts/|bash ${ENGINE_REL}/scripts/|g" \
            -e "s|python3 scripts/|python3 ${ENGINE_REL}/scripts/|g" \
            -e "s|\`scripts/|\`${ENGINE_REL}/scripts/|g" \
            -e 's#`/start-the-day`#`/fx-start-the-day`#g' \
            -e 's#`/coldstart`#`/fx-coldstart`#g' \
            -e 's#`/update`#`/fx-update`#g' \
      > "$TARGET/$ENGINE_REL/PROTOCOL.md"
    echo "$ENGINE_REL/PROTOCOL.md" >> "$PF_CREATED_FILE"
    echo "Wrote $ENGINE_REL/PROTOCOL.md"
    fx_keep_replaced "$ENGINE_REL/PROTOCOL.md" "$PF_TMP/PROTOCOL.old"
  fi
elif [[ -f "$TL_PROTOCOL_SRC" ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    if grep -qxF "$TL_START_MARKER" "$TARGET/CLAUDE.md" 2>/dev/null; then
      echo "[dry-run] would refresh the team-lead-protocol.md section of $TARGET/CLAUDE.md"
    else
      echo "[dry-run] would append team-lead-protocol.md to $TARGET/CLAUDE.md"
    fi
  else
    TL_BLOCK_TMP="$(mktemp)"
    sed "s|${SOURCE_REPO}|${TARGET_REPO}|g" "$TL_PROTOCOL_SRC" > "$TL_BLOCK_TMP"
    rm -f "$PF_TMP/CLAUDE.old"
    [[ ! -f "$TARGET/CLAUDE.md" ]] || cp "$TARGET/CLAUDE.md" "$PF_TMP/CLAUDE.old"
    TL_RESULT="$(python3 "$ROOT_FILES_PY" block-apply "$TARGET/CLAUDE.md" "$TL_START_MARKER" "$TL_END_MARKER" "$TL_BLOCK_TMP")" || { rm -f "$TL_BLOCK_TMP"; exit "$ROOT_FILES_EXIT"; }
    rm -f "$TL_BLOCK_TMP"
    echo "CLAUDE.md team-lead-protocol section: $TL_RESULT"
    [[ "$TL_RESULT" != replaced ]] || fx_keep_replaced CLAUDE.md "$PF_TMP/CLAUDE.old"
  fi
fi

# 7. Slash command scaffolding note: .claude/commands/*.md was already
#    installed by the BOOTSTRAP_PATHS loop above (step 2).

# 8. Create loop-metrics.jsonl placeholder.
#     start-the-day.sh warns "missing" when this file is absent; it must exist
#     even if empty so the freshness check can produce a meaningful age readout
#     after the first real /loop iteration writes a row.
LOOP_METRICS_TARGET="$TARGET/.autonomous-team/loop-metrics.jsonl"
if [[ ! -f "$LOOP_METRICS_TARGET" ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would create placeholder: $LOOP_METRICS_TARGET"
  else
    mkdir -p "$(dirname "$LOOP_METRICS_TARGET")"
    fx_unlink "$LOOP_METRICS_TARGET"
    touch "$LOOP_METRICS_TARGET"
    echo "Created placeholder: $LOOP_METRICS_TARGET"
  fi
else
  echo "[=] loop-metrics.jsonl already exists: $LOOP_METRICS_TARGET"
fi

# 9. Register SubagentStop hook in $TARGET/.claude/settings.json (project-local).
#     The hook is required for real verdict/duration telemetry in stats.duckdb.
#     Without it, every agent_run row lands with verdict=unknown and duration≈0.6s.
#     Uses the same idempotent JSON-merge pattern as step 11 (PreToolUse sandbox hook).
#
#     D#2232: this used to wire post-agent-hook.sh directly, which is
#     argument-driven (--role/--verdict) and exits 1 on the no-args/stdin-JSON
#     payload Claude Code actually sends for SubagentStop -- so telemetry never
#     ran for any adopter. The correct target is subagent-stop-hook.sh, the
#     stdin-JSON adapter that parses the payload and then calls
#     post-agent-hook.sh with the arguments it requires.
#
#     Because this drifted silently, an already-bootstrapped project may still
#     have the stale post-agent-hook.sh command sitting in its SubagentStop
#     array. The merge below removes any entry that references
#     post-agent-hook.sh (matched by path suffix, so both the
#     $CLAUDE_PROJECT_DIR and absolute-path spellings are caught) before
#     adding the adapter entry, so migrating a broken project converges on
#     exactly one telemetry entry instead of appending a second one next to
#     the stale one. Only hooks referencing that suffix are touched --
#     install-sandbox-hook.sh's own SubagentStop entry
#     (hooks/subagent_stop_dial_audit.py) lives in the same array and is left
#     alone either way.
SETTINGS_FILE_STOP="$TARGET/.claude/settings.json"
STOP_HOOK_CMD='bash "$CLAUDE_PROJECT_DIR/scripts/subagent-stop-hook.sh"'
[[ "$LAYOUT" == "2" ]] && STOP_HOOK_CMD="bash \"\$CLAUDE_PROJECT_DIR/$ENGINE_REL/scripts/subagent-stop-hook.sh\""
# Only the entries the engine itself once wrote are removed, never a hook that merely
# ends the same way.
STOP_HOOK_STALE="bash \"\$CLAUDE_PROJECT_DIR/scripts/post-agent-hook.sh\""$'\n'"bash \"${FX_REAL_TARGET:-$TARGET}/scripts/post-agent-hook.sh\""
STOP_HOOK_ADAPTER_SUFFIX='/scripts/subagent-stop-hook.sh'
rm -f "$PF_TMP/settings.old"
[[ "$DRY_RUN" == "true" || ! -f "$SETTINGS_FILE_STOP" ]] || cp -p "$SETTINGS_FILE_STOP" "$PF_TMP/settings.old"
if [[ "$DRY_RUN" == "true" ]]; then
  STOP_STATUS=$(FX_STALE="$STOP_HOOK_STALE" python3 -c "
import json, os, sys

STALE = os.environ['FX_STALE'].split(chr(10))
ADAPTER_SUFFIX = '$STOP_HOOK_ADAPTER_SUFFIX'

def references(cmd, suffix):
    if not isinstance(cmd, str):
        return False
    return cmd.rstrip('\"').rstrip(\"'\").endswith(suffix)

try:
    s = json.load(open('$SETTINGS_FILE_STOP'))
except Exception:
    s = {}

has_stale = False
has_adapter = False
for e in s.get('hooks', {}).get('SubagentStop', []) or []:
    if not isinstance(e, dict):
        continue
    for h in e.get('hooks', []) or []:
        if not isinstance(h, dict):
            continue
        cmd = h.get('command', '')
        if cmd in STALE:
            has_stale = True
        if references(cmd, ADAPTER_SUFFIX):
            has_adapter = True

if has_stale:
    print('MIGRATE')
elif has_adapter:
    print('PRESENT')
else:
    print('ADD')
" 2>/dev/null)
  case "$STOP_STATUS" in
    PRESENT)
      echo "[dry-run] .claude/settings.json: SubagentStop hook already registered — skipping"
      ;;
    MIGRATE)
      echo "[dry-run] would replace stale post-agent-hook.sh SubagentStop entry with:"
      echo "[dry-run]   command: $STOP_HOOK_CMD"
      ;;
    *)
      echo "[dry-run] would register SubagentStop hook in $SETTINGS_FILE_STOP"
      echo "[dry-run]   command: $STOP_HOOK_CMD"
      ;;
  esac
else
  mkdir -p "$TARGET/.claude"
  if [[ ! -f "$SETTINGS_FILE_STOP" ]]; then
    fx_unlink "$SETTINGS_FILE_STOP"
    echo '{}' > "$SETTINGS_FILE_STOP"
  fi
  python3 - "$SETTINGS_FILE_STOP" "$STOP_HOOK_CMD" "$STOP_HOOK_STALE" "$STOP_HOOK_ADAPTER_SUFFIX" <<'STOP_SETTINGS_PY'
import json, os, sys
settings_path  = sys.argv[1]
hook_command   = sys.argv[2]
stale_commands = sys.argv[3].split("\n")
adapter_suffix = sys.argv[4]

sys.path.insert(0, os.environ["FX_BOOTSTRAP_DIR"])
from root_files import write_json_like
with open(settings_path, newline="") as f:
    original_text = f.read()
settings = json.loads(original_text)
hooks = settings.setdefault("hooks", {})
subagent_stop = hooks.setdefault("SubagentStop", [])

def references(cmd, suffix):
    if not isinstance(cmd, str):
        return False
    return cmd.rstrip('"').rstrip("'").endswith(suffix)

# Remove any entry wired to the stale post-agent-hook.sh command (the pre-fix
# wiring bug). Only hooks referencing the stale path are touched -- other
# tools' SubagentStop entries (e.g. install-sandbox-hook.sh's
# subagent_stop_dial_audit.py) are left exactly as they are.
removed_stale = False
migrated_subagent_stop = []
for entry in subagent_stop:
    if not isinstance(entry, dict):
        migrated_subagent_stop.append(entry)
        continue
    original_hooks = entry.get("hooks", []) or []
    kept_hooks = [
        h for h in original_hooks
        if not (isinstance(h, dict) and h.get("command") in stale_commands)
    ]
    if len(kept_hooks) != len(original_hooks):
        removed_stale = True
    if kept_hooks or not original_hooks:
        if kept_hooks != original_hooks:
            entry = dict(entry)
            entry["hooks"] = kept_hooks
        migrated_subagent_stop.append(entry)
    # else: entry's only hook(s) were stale -- drop the whole entry
subagent_stop = migrated_subagent_stop
hooks["SubagentStop"] = subagent_stop

def _has_adapter(entry):
    for h in entry.get("hooks", []) or []:
        if isinstance(h, dict) and references(h.get("command"), adapter_suffix):
            return True
    return False

already = any(_has_adapter(e) for e in subagent_stop if isinstance(e, dict))
added = False
if not already:
    subagent_stop.append({
        "matcher": ".*",
        "hooks": [{"type": "command", "command": hook_command}],
    })
    added = True

if removed_stale or added:
    write_json_like(settings_path, original_text, settings)
    if removed_stale and added:
        print(f"Replaced stale post-agent-hook.sh SubagentStop entry with adapter in {settings_path}")
    elif added:
        print(f"Registered SubagentStop hook in {settings_path}")
    else:
        print(f"Removed stale post-agent-hook.sh SubagentStop entry in {settings_path}")
else:
    print(f".claude/settings.json: SubagentStop hook already registered")
STOP_SETTINGS_PY
fi

# 10. hooks/ install note: already installed by the BOOTSTRAP_PATHS loop
#     above (step 2) — derived from the live hooks/ tree rather than the 2
#     files loop-bootstrap/hooks/ used to hand-carry (live hooks/ has grown
#     to 9 files; the snapshot never caught up).

# 11. .claude/settings.json — register the sandbox hook (C2) and the hook that posts
#     what a finished agent left for a Discussion. Each is added where its matcher
#     does not have it yet, so an update brings an older install up to date.
#     Which of the engine's own hooks an install does not get, and why, is listed
#     in tests/test_installed_hooks.py.
SETTINGS_FILE="$TARGET/.claude/settings.json"
HOOK_DIR='$CLAUDE_PROJECT_DIR/hooks'
[[ "$LAYOUT" == "2" ]] && HOOK_DIR="\$CLAUDE_PROJECT_DIR/$ENGINE_REL/hooks"
HOOK_CMD="python3 \"$HOOK_DIR/sandbox.py\""
OUTBOX_HOOK_CMD="python3 \"$HOOK_DIR/discussion_outbox_stop.py\""
if [[ "$DRY_RUN" != "true" ]]; then
  mkdir -p "$TARGET/.claude"
  if [[ ! -f "$SETTINGS_FILE" ]]; then
    fx_unlink "$SETTINGS_FILE"
    echo '{}' > "$SETTINGS_FILE"
  fi
fi
python3 - "$SETTINGS_FILE" "$HOOK_CMD" "$OUTBOX_HOOK_CMD" "$DRY_RUN" <<'SETTINGS_PY'
import json, os, shlex, sys
settings_path, sandbox, outbox, dry_run = sys.argv[1:5]
sys.path.insert(0, os.environ["FX_BOOTSTRAP_DIR"])
from root_files import write_json_like
original_text = "{}"
if os.path.isfile(settings_path):  # a dry run may come before there is one
    with open(settings_path, newline="") as f:
        original_text = f.read()
try:
    settings = json.loads(original_text)
except ValueError:
    if dry_run != "true":
        raise
    print(f"[dry-run] .claude/settings.json cannot be read as it is: {settings_path}")
    sys.exit(0)
hooks = settings.setdefault("hooks", {})

project = os.path.dirname(os.path.dirname(os.path.abspath(settings_path)))

def _outbox_path(command):
    """The path `python3 [flags] .../discussion_outbox_stop.py` runs, or None for any other command."""
    try:
        words = shlex.split(str(command))
    except ValueError:
        return None
    if len(words) < 2 or os.path.basename(words[0]) not in ("python", "python3") \
            or os.path.basename(words[-1]) != "discussion_outbox_stop.py" \
            or not all(word.startswith("-") for word in words[1:-1]):
        return None
    path = words[-1].replace("${CLAUDE_PROJECT_DIR}", "$CLAUDE_PROJECT_DIR")
    if path.startswith(project + os.sep):
        path = "$CLAUDE_PROJECT_DIR" + path[len(project):]
    return os.path.normpath(path)

# A hand-added one that leads somewhere else would keep ours out, and nothing would post.
ours = _outbox_path(outbox)
replaced = 0
for entry in list(hooks.get("SubagentStop") or []):
    if not isinstance(entry, dict):
        continue
    kept = []
    for h in entry.get("hooks", []) or []:
        found = _outbox_path(h.get("command")) if isinstance(h, dict) else None
        if found not in (None, ours):
            replaced += 1
            print(f"{'[dry-run] would replace' if dry_run == 'true' else 'Replaced'} a Discussion outbox hook "
                  f"that does not lead to the installed file: {h.get('command')!r}")
        else:
            kept.append(h)
    if len(kept) != len(entry.get("hooks", []) or []):
        entry["hooks"] = kept
        if not kept:
            hooks["SubagentStop"].remove(entry)

def _has(event, matcher, command):
    for entry in hooks.get(event) or []:
        if not isinstance(entry, dict) or (matcher is not None and entry.get("matcher") != matcher):
            continue
        for h in entry.get("hooks", []) or []:
            if not isinstance(h, dict):
                continue
            # Our outbox hook is ours however it is spelled: a second one would post twice.
            if h.get("command") == command or (command == outbox and _outbox_path(h.get("command")) == ours):
                return True
    return False

wanted = [("PreToolUse", tool, sandbox) for tool in ("Bash", "Edit", "Write", "NotebookEdit", "Agent", "EnterWorktree")]
wanted.append(("SubagentStop", ".*", outbox))
added = [w for w in wanted if not _has(w[0], w[1] if w[0] == "PreToolUse" else None, w[2])]
if dry_run == "true":
    print(f"[dry-run] would register {len(added)} engine hook(s) in {settings_path}" if added
          else "[dry-run] .claude/settings.json: engine hooks already registered")
    sys.exit(0)
for event, matcher, command in added:
    hooks.setdefault(event, []).append({"matcher": matcher, "hooks": [{"type": "command", "command": command}]})
if added or replaced:
    write_json_like(settings_path, original_text, settings)
    print(f"Registered {len(added)} engine hook(s) in {settings_path}")
else:
    print(f".claude/settings.json: engine hooks already registered")
SETTINGS_PY
[[ "$DRY_RUN" == "true" ]] \
  || fx_keep_replaced .claude/settings.json "$PF_TMP/settings.old" "the engine changed hook entries in it. The file as it was is saved in"

# 12. scripts/hooks/post-merge.d/ and post-agent.d/ install note: already
#     installed by the BOOTSTRAP_PATHS loop above (step 2), as part of the
#     derived scripts/ tree.

# 13. GitHub labels: runs after the commit (they act on GitHub, not on the
#     staged tree) -- see "Post-commit steps" below.

# 14. .mcp.json (I1): merge, never overwrite. The engine needs no MCP server of
#     its own today, so the template names none and nothing is written; a
#     server the template names is added only when the user's file lacks that
#     name. A user's servers and layout are kept. Full-line // comments from an
#     older template are removed (original saved first).
MCP_TEMPLATE="$SCRIPT_DIR/templates/.mcp.json.template"
MCP_DST="$TARGET/.mcp.json"
if [[ ! -f "$MCP_TEMPLATE" ]]; then
  echo "WARNING: loop-bootstrap/templates/.mcp.json.template not found — skipping MCP merge."
elif [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] .mcp.json: would merge the engine's servers (none today) into $MCP_DST"
else
  # An older engine's .mcp.json had // comment lines; they are removed and the
  # original is saved in this run's adopted-originals directory first.
  MCP_RESULT="$(FX_BACKUP_DIR="$TARGET/$PF_BACKUP_REL" python3 "$ROOT_FILES_PY" mcp-merge "$MCP_DST" "$MCP_TEMPLATE")" || exit "$ROOT_FILES_EXIT"
  echo ".mcp.json: $MCP_RESULT"
  # A file the engine created is the engine's to remove; a merged one is the user's.
  [[ "$MCP_RESULT" == created ]] && echo ".mcp.json" >> "$PF_CREATED_FILE"
fi

# 15. requirements.txt template + setup-deps.sh (I3).
#     Provides the list of Python packages fx_engine/ needs. Operator runs
#     `bash scripts/setup-deps.sh` to install after bootstrap. Deliberately
#     curated (see the BOOTSTRAP_PATHS loop's comment above) rather than
#     copied verbatim from the live root requirements.txt.
REQ_TEMPLATE="$SCRIPT_DIR/templates/requirements.txt.template"
REQ_DST="$TARGET/requirements.txt"
REQ_SIDECAR="$TARGET/requirements-fulcrumaxe.txt"

if [[ -f "$REQ_TEMPLATE" && "$LAYOUT" == "2" ]]; then
  # Layout 2: the engine's list lives with the engine and is the engine's to
  # refresh. The project's own requirements.txt is never read or written.
  REQ_L2="$TARGET/$ENGINE_REL/requirements.txt"
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would copy: $REQ_TEMPLATE → $REQ_L2"
  elif [[ -f "$REQ_L2" ]] && cmp -s "$REQ_TEMPLATE" "$REQ_L2"; then
    echo "[=] $ENGINE_REL/requirements.txt already holds the engine's list"
  else
    mkdir -p "$TARGET/$ENGINE_REL"
    fx_unlink "$REQ_L2"
    cp -P "$REQ_TEMPLATE" "$REQ_L2"
    chmod u+w "$REQ_L2"
    echo "$ENGINE_REL/requirements.txt" >> "$PF_CREATED_FILE"
    echo "Installed $ENGINE_REL/requirements.txt"
  fi
elif [[ -f "$REQ_TEMPLATE" ]]; then
  if [[ -f "$REQ_DST" ]]; then
    # The user's requirements.txt is never touched. The engine's list goes next
    # to it, refreshed on every run, and setup-deps.sh / bootstrap-deps.sh read
    # both. A requirements.txt that already equals the engine's list (an earlier
    # install) needs no sidecar.
    if cmp -s "$REQ_TEMPLATE" "$REQ_DST"; then
      echo "[=] requirements.txt already holds the engine's list — no sidecar needed"
    elif [[ "$DRY_RUN" == "true" ]]; then
      echo "[dry-run] requirements.txt exists — would write the engine's list to $REQ_SIDECAR"
    else
      python3 "$ROOT_FILES_PY" copy "$REQ_TEMPLATE" "$REQ_SIDECAR" || exit "$ROOT_FILES_EXIT"
      echo "requirements-fulcrumaxe.txt" >> "$PF_CREATED_FILE"
      echo "requirements.txt is yours and was left alone; the engine's dependencies are in requirements-fulcrumaxe.txt"
    fi
  elif [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would copy: $REQ_TEMPLATE → $REQ_DST"
  else
    fx_unlink "$REQ_DST"
    cp -P "$REQ_TEMPLATE" "$REQ_DST"
    chmod u+w "$REQ_DST"
    echo "requirements.txt" >> "$PF_CREATED_FILE"
    echo "Installed requirements.txt → $REQ_DST"
  fi
else
  echo "WARNING: loop-bootstrap/templates/requirements.txt.template not found — skipping."
fi

# 16. Control-plane defaults (I6) — conservative fork defaults for config.json.
#     Written to <target>/.autonomous-team/config.json if absent.
#     fx_engine/control_plane.py reads THIS exact filename (config.json, not
#     control-plane.json — see fx_engine/control_plane.py's _CONFIG_PATH) and
#     merges it over its hardcoded defaults. Getting the filename wrong here
#     meant the file installed but was never actually read: server startup
#     (fx_engine/spawn_guard.py's assert_gate_present()) hard-fails whenever
#     gates.allow_claude_spawn is absent from config.json, which it always
#     was, because nothing else in this pipeline creates config.json either
#     (D#1872 item 19b — reproduced via PR #1880's README walkthrough).
CP_DEFAULTS_TEMPLATE="$SCRIPT_DIR/templates/control-plane-defaults.json.template"
CP_DEFAULTS_DST="$TARGET/.autonomous-team/config.json"
if [[ -f "$CP_DEFAULTS_TEMPLATE" ]]; then
  if [[ -f "$CP_DEFAULTS_DST" ]]; then
    echo "[=] .autonomous-team/config.json already exists — skipping"
    # An earlier install wrote this limit. The file is the project's: say, do not change.
    python3 -I -c '
import json, sys
p = json.load(open(sys.argv[1])).get("policies", {})
if p.get("code-reviewer", {}).get("max_concurrent") == 2 and "concurrency_cap_total" not in p.get("team_lead", {}):
    print("NOTE: policies.code-reviewer.max_concurrent is still 2 in .autonomous-team/config.json, so a reviewer "
          "cannot start once 2 agents of any kind run. Nothing was changed. New installs set "
          "policies.team_lead.concurrency_cap_total (6) and concurrency_cap_executors (3) instead.")
' "$CP_DEFAULTS_DST" 2>/dev/null || true
  elif [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would copy: $CP_DEFAULTS_TEMPLATE → $CP_DEFAULTS_DST"
  else
    mkdir -p "$TARGET/.autonomous-team"
    fx_unlink "$CP_DEFAULTS_DST"
    cp -P "$CP_DEFAULTS_TEMPLATE" "$CP_DEFAULTS_DST"
    chmod u+w "$CP_DEFAULTS_DST"
    echo "Installed control-plane defaults → $CP_DEFAULTS_DST"
    echo "NOTE: Edit to adjust concurrency caps and feature gates for your project."
  fi
else
  echo "WARNING: loop-bootstrap/templates/control-plane-defaults.json.template not found — skipping."
fi

# 16b. bot_account (D#2219) — scripts/lib/external_intake_gate.py's trust
#      gate hard-fails resolving BOT_ACCOUNT until a "bot_account" field
#      exists in .autonomous-team/config.json, and nothing in this pipeline
#      ever wrote one: the file this step installs above is a static
#      template, and no per-adopter identity was ever merged into it. That
#      blocks the project's very first Discussion until an operator sets it
#      by hand.
#
#      The value is the authenticated account this same run already used to
#      create labels in step 13 above — resolve it the same way
#      scripts/provision-dial-allowlist.sh resolves its operator login
#      (`gh api user --jq .login`), and merge it into config.json only if
#      the key isn't already set, so an operator's own value (or a prior
#      bootstrap's) is never clobbered.
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would resolve the authenticated gh account and write bot_account into $CP_DEFAULTS_DST if not already set"
elif [[ -f "$CP_DEFAULTS_DST" ]]; then
  BOT_ACCOUNT_LOGIN=""
  BOT_ACCOUNT_NODE_ID=""
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    # One request gives login and node id together, so the pinned id
    # belongs to the same authenticated account as the login. A failed call
    # (for example a 403 for an App installation token) prints its error JSON
    # on stdout, so only a successful exit is read, and both values are
    # validated before either is written.
    if BOT_ACCOUNT_PAIR="$(gh api user --jq '[.login, .node_id] | @tsv' 2>/dev/null)"; then
      IFS=$'\t' read -r BOT_ACCOUNT_LOGIN BOT_ACCOUNT_NODE_ID <<<"$BOT_ACCOUNT_PAIR" || true
    fi
    BOT_LOGIN_RE='^[A-Za-z0-9]([A-Za-z0-9-]{0,38})(\[bot\])?$'
    BOT_NODE_ID_RE='^[A-Za-z0-9_=-]{4,}$'
    if ! [[ "$BOT_ACCOUNT_LOGIN" =~ $BOT_LOGIN_RE && "$BOT_ACCOUNT_NODE_ID" =~ $BOT_NODE_ID_RE ]]; then
      BOT_ACCOUNT_LOGIN=""
      BOT_ACCOUNT_NODE_ID=""
    fi
  fi
  if [[ -n "$BOT_ACCOUNT_LOGIN" ]]; then
    python3 - "$CP_DEFAULTS_DST" "$BOT_ACCOUNT_LOGIN" "$BOT_ACCOUNT_NODE_ID" <<'BOT_ACCOUNT_PY'
import json
import sys

path, login, node_id = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    cfg = json.load(f)

changed = False
if cfg.get("bot_account"):
    print(f"[=] bot_account already set in {path} — leaving as-is")
else:
    cfg["bot_account"] = login
    changed = True
    # Pin the id only alongside a login we just wrote, and never replace one.
    if node_id and not cfg.get("bot_account_id"):
        cfg["bot_account_id"] = node_id
if changed:
    if __import__("os").path.islink(path):
        __import__("os").unlink(path)
    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    print(f"Wrote bot_account={login!r} to {path}")
BOT_ACCOUNT_PY
  else
    echo "[!] WARN: could not resolve the authenticated GitHub account (gh absent or not logged in) — bot_account NOT written to ${FX_REAL_TARGET:-$TARGET}/.autonomous-team/config.json." >&2
    echo "    external_intake_gate.py will refuse to classify any Discussion until you add it by hand:" >&2
    echo "    add a \"bot_account\": \"<your-automation-account-login>\" field to ${FX_REAL_TARGET:-$TARGET}/.autonomous-team/config.json" >&2
  fi
else
  echo "[!] WARN: $CP_DEFAULTS_DST not present — bot_account not written (control-plane-defaults.json.template missing above?)." >&2
fi

# 16c. config.json "repo" field (D#2226) — same idempotent merge idiom as
#      bot_account above, but for the field scripts/lib/repo-resolve.sh and
#      ts-backend/src/config/repo.ts's resolveRepo() treat as their
#      HIGHEST-priority source (ahead of GH_REPO/_REPO env vars, ahead of the
#      hardcoded DEFAULT_REPO fallback). Neither --mode actually wrote this
#      field before this step existed -- step 19 below only ever wrote
#      project.json's "repo", a separate file with separate readers
#      (fx_engine/_repo.py and friends). --mode existing repos that appeared
#      to have config.json's "repo" set were carrying a value someone added
#      by hand, not something either mode's script path produced; a fork
#      relying on the documented precedence order would otherwise silently
#      fall through to DEFAULT_REPO (this project's own slug) the first time
#      GH_REPO/_REPO weren't set, regardless of --mode. Write it here, from
#      the same already-validated $TARGET_REPO used for the sed pass, so both
#      modes get it identically and un-guessed -- never overwriting a value
#      an operator (or a prior bootstrap) already set.
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would write \"repo\": \"$TARGET_REPO\" into $CP_DEFAULTS_DST if not already set"
elif [[ -f "$CP_DEFAULTS_DST" ]]; then
  cp -p "$CP_DEFAULTS_DST" "$PF_TMP/config.old"
  python3 - "$CP_DEFAULTS_DST" "$TARGET_REPO" <<'CONFIG_REPO_PY'
import json
import sys

path, repo = sys.argv[1], sys.argv[2]
with open(path) as f:
    cfg = json.load(f)

if cfg.get("repo"):
    print(f"[=] repo already set in {path} — leaving as-is")
else:
    cfg["repo"] = repo
    if __import__("os").path.islink(path):
        __import__("os").unlink(path)
    with open(path, "w") as f:
        json.dump(cfg, f, indent=2)
        f.write("\n")
    print(f"Wrote repo={repo!r} to {path}")
CONFIG_REPO_PY
  # A config.json this run has just created is not a person's file yet.
  [[ ! -f "${FX_REAL_TARGET:-$TARGET}/.autonomous-team/config.json" ]] \
    || fx_keep_replaced .autonomous-team/config.json "$PF_TMP/config.old" "the engine added \"repo\" to it. The file as it was is saved in"
else
  echo "[!] WARN: $CP_DEFAULTS_DST not present — repo field not written (control-plane-defaults.json.template missing above?)." >&2
fi

# 17. Team-log Issue auto-create: runs after the commit, see "Post-commit steps".

# 18. jsonl-rotation config (D#976) — install default rotation thresholds.
#     scripts/sweep-jsonl.sh reads .autonomous-team/jsonl-rotation.json first,
#     then falls back to templates/jsonl-rotation.json. Ship the template.
JSONL_ROT_SRC="$SCRIPT_DIR/templates-extra/jsonl-rotation.json"
JSONL_ROT_DST="$(fx_eng)/templates/jsonl-rotation.json"
if [[ -f "$JSONL_ROT_SRC" ]]; then
  if [[ -f "$JSONL_ROT_DST" ]]; then
    echo "[=] templates/jsonl-rotation.json already exists — skipping"
  elif [[ "$DRY_RUN" == "true" ]]; then
    echo "[dry-run] would copy: $JSONL_ROT_SRC → $JSONL_ROT_DST"
  else
    mkdir -p "$(fx_eng)/templates"
    fx_unlink "$JSONL_ROT_DST"
    cp -P "$JSONL_ROT_SRC" "$JSONL_ROT_DST"
    chmod u+w "$JSONL_ROT_DST"
    echo "${ENGINE_REL:+$ENGINE_REL/}templates/jsonl-rotation.json" >> "$PF_CREATED_FILE"
    echo "Installed jsonl-rotation default config → $JSONL_ROT_DST"
  fi
else
  echo "WARNING: loop-bootstrap/templates-extra/jsonl-rotation.json not found — JSONL sweeper will use built-in defaults."
fi

# 19. Minimal .autonomous-team/project.json "repo" field, if absent.
#     fx_engine/_repo.py (D#1870) resolves the repo slug at import time with
#     no hardcoded fallback — AUTONOMOUS_TEAM_REPO env, then
#     <state_dir>/project.json, then repo-root .autonomous-team/project.json,
#     then a loud RuntimeError. Full project.json (dashboard_port, language,
#     hub_files, ...) is scripts/coldstart-project.sh's job, run as a
#     separate step after bootstrap per the "Next steps" printed below — but
#     without at least a "repo" field here, fx_engine.server cannot import
#     until the operator remembers to run that second script, which is
#     exactly the kind of silent gap D#1890's own import-smoke-test (step 20
#     below) exists to catch rather than assume away. coldstart-project.sh
#     merges into this file rather than overwriting it, so writing a minimal
#     one here does not conflict with running it afterward.
PROJECT_JSON_DST="$TARGET/.autonomous-team/project.json"
if [[ -f "$PROJECT_JSON_DST" ]]; then
  echo "[=] .autonomous-team/project.json already exists — skipping (repo field not modified)"
elif [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would create: $PROJECT_JSON_DST with \"repo\": \"$TARGET_REPO\""
else
  mkdir -p "$TARGET/.autonomous-team"
  python3 - "$PROJECT_JSON_DST" "$TARGET_REPO" <<'PROJECT_JSON_PY'
import json, sys
dst, repo = sys.argv[1], sys.argv[2]
if __import__("os").path.islink(dst):
    __import__("os").unlink(dst)
with open(dst, "w") as f:
    json.dump({"repo": repo}, f, indent=2)
    f.write("\n")
PROJECT_JSON_PY
  echo "Created $PROJECT_JSON_DST with \"repo\": \"$TARGET_REPO\" (run scripts/coldstart-project.sh to fill in the rest)"
fi

# 19a. .autonomous-team/engine-install.json baseline stamp (D#2335 PR 1) —
#      records which engine commit this install was bootstrapped/updated
#      from, so scripts/update-check.sh has something to compare against
#      upstream. Nothing wrote this before D#2335: bootstrap.sh had no
#      rev-parse/VERSION/engine_commit write of any kind (grepped and
#      confirmed zero hits across bootstrap.sh, coldstart.sh,
#      coldstart-unified.sh before this PR). Pre-existing installs that
#      never ran this step correctly report "cannot determine" with a
#      named remedy (`--record-baseline`) rather than update-check.sh
#      guessing a baseline it never saw.
#
#      A new, distinct, engine-owned file — deliberately NOT a key inside
#      config.json or project.json, both of which carry local divergence
#      (I6 above) that an update must never touch.
#
#      This step runs on EVERY bootstrap invocation (including --force
#      re-runs), unlike the `[[ -f ... ]] skip` guards above — an update
#      is exactly the moment this stamp is supposed to move forward. This
#      does not reopen the idempotency contract those other steps protect:
#      config.json, project.json and everything else this script writes
#      are unaffected by this step running unconditionally, and
#      tests/test_loop_bootstrap_extended.sh's whole-tree idempotency
#      check excludes this one path (bootstrapped_at is wall-clock, not
#      content) with a comment explaining why, right at that check.
#
#      engine_commit is read from REPO_ROOT (the engine tree currently
#      running this script), not from an env var some caller might not
#      have set. In an export or a plugin tarball with no .git, rev-parse
#      fails and this deliberately records `engine_commit: null` — that is
#      what makes update-check.sh report reason=no_baseline_recorded
#      instead of inventing a fake baseline for a build with no real one.
#
#      "source" is a best-effort install-shape guess for humans reading
#      the stamp; nothing in the Spec's acceptance criteria depends on its
#      exact value, only on the key existing.
#
#      "source_repo" is deliberately NOT derived from the $SOURCE_REPO sed
#      key above — that variable is documented at length (bootstrap.sh:65-
#      91) as a REWRITE key that may legitimately still hold the pre-
#      rename slug for parts of the corpus, not "this engine's current
#      upstream identity". Using it here would make update-check.sh
#      compare against a slug that may not resolve on GitHub at all. A
#      dedicated LOOP_BOOTSTRAP_ENGINE_REPO override (mirroring the
#      LOOP_BOOTSTRAP_SOURCE_REPO pattern) exists for forks; the default
#      matches the canonical engine identity, same as the worked example
#      in the Spec's own Implementation Notes.
ENGINE_INSTALL_JSON_DST="$TARGET/.autonomous-team/engine-install.json"
# Migrating: the install record keeps its old engine_commit until migrate_layout.py
# finish stamps layout 2, so a retry after a failure still compares against the
# build that wrote the old files. The new record goes aside and finish adopts it.
[[ "$MIGRATE" == "true" && "$DRY_RUN" != "true" ]] && ENGINE_INSTALL_JSON_DST="$MIG_TMP/engine-install.new.json"
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would create/refresh: $ENGINE_INSTALL_JSON_DST"
else
  mkdir -p "$TARGET/.autonomous-team"
  ENGINE_COMMIT_VAL="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || echo "")"
  # A tarball has no .git: let the caller name the pinned commit. Only a full
  # lowercase 40-hex sha is taken; anything else leaves the commit null.
  if [[ -z "$ENGINE_COMMIT_VAL" && "${LOOP_BOOTSTRAP_ENGINE_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]]; then
    ENGINE_COMMIT_VAL="$LOOP_BOOTSTRAP_ENGINE_COMMIT"
  fi
  ENGINE_VERSION_VAL=""
  if [[ -f "$REPO_ROOT/engine/VERSION" ]]; then
    ENGINE_VERSION_VAL="$(tr -d '[:space:]' < "$REPO_ROOT/engine/VERSION")"
  fi
  if [[ -d "$REPO_ROOT/.git" ]]; then
    ENGINE_SOURCE_KIND="clone"
  elif [[ -f "$REPO_ROOT/.claude-plugin/plugin.json" ]]; then
    ENGINE_SOURCE_KIND="plugin"
  else
    ENGINE_SOURCE_KIND="export"
  fi
  # The public engine repo, not the Discussion-plane slug (D#2598 fix-round
  # item 2): this used to default to autonomous-agent-7/fulcrumaxe, which is
  # this project's private Discussions repo, not where its engine source
  # actually lives. No sed-proofing needed for this literal — unlike
  # scripts/update-check.sh, this file (loop-bootstrap/bootstrap.sh) is
  # never copied into a bootstrapped target at all.
  ENGINE_CANONICAL_REPO="${LOOP_BOOTSTRAP_ENGINE_REPO:-fulcrumaxe/fulcrumaxe}"
  python3 - "$ENGINE_INSTALL_JSON_DST" "$ENGINE_VERSION_VAL" "$ENGINE_COMMIT_VAL" "$ENGINE_SOURCE_KIND" "$ENGINE_CANONICAL_REPO" "$([[ "$MIGRATE" == "true" ]] && echo 1 || echo "$LAYOUT")" <<'ENGINE_INSTALL_PY'
import json, sys
from datetime import datetime, timezone

dst, engine_version, engine_commit, source_kind, source_repo, layout = sys.argv[1:7]
data = {
    "engine_version": engine_version or None,
    "engine_commit": engine_commit or None,
    "source": source_kind,
    "source_repo": source_repo,
    "bootstrapped_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
}
# Layout 1 stays keyless (absent means 1); layout 2 records itself.
if layout == "2":
    data["layout"] = 2
if __import__("os").path.islink(dst):
    __import__("os").unlink(dst)
with open(dst, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
ENGINE_INSTALL_PY
  echo "Wrote $ENGINE_INSTALL_JSON_DST (engine_commit=${ENGINE_COMMIT_VAL:-null})"
fi

# 20. Post-copy identifier rewrite (D#1890) — apply the source→target repo
#     rewrite across every directory this script wrote to via
#     rsync_bootstrap_dir() above, closing the "bulk copy bypasses the
#     rewrite" gap. Individually do_install()'d files (agents, commands,
#     the deliberate-variant scripts, residue scripts, templates) are
#     harmless to re-sweep here too — sed is idempotent — so this single
#     pass covers the whole installed tree rather than trying to track
#     which install path touched what.
if [[ "$DRY_RUN" != "true" ]]; then
  echo ""
  echo "==> rewriting ${SOURCE_REPO} → ${TARGET_REPO} across the installed tree"
  # A card the run kept as the person's is not among them.
  FX_REWRITE_ONLY="$PF_TMP/rewrite.txt"
  cut -f1 "$PF_PAYLOAD_FILE" | grep -vxF -f "$PF_KEPT_FILE" > "$FX_REWRITE_ONLY" || true
  rewrite_tree_identifiers "$(fx_eng)/fx_engine"
  rewrite_tree_identifiers "$(fx_eng)/scripts"
  rewrite_tree_identifiers "$(fx_eng)/hooks"
  if [[ "$LAYOUT" == "2" ]]; then
    # Only the engine's own fx-* files; an agent or command of the project's is not ours to edit.
    rewrite_tree_identifiers "$TARGET/.claude/agents" 'fx-*.md'
    rewrite_tree_identifiers "$TARGET/.claude/commands" 'fx-*.md'
  else
    rewrite_tree_identifiers "$TARGET/.claude/agents"
    rewrite_tree_identifiers "$TARGET/.claude/commands"
  fi
fi

# 21. Adopter .gitignore (D#2235) — install a curated, marker-guarded block
#     so a fresh coldstart leaves `git status` showing only files the
#     adopter is meant to commit, instead of 11+ unexplained runtime-state
#     entries. Ships the curated template below, NOT the engine's own
#     .gitignore — that one carries internal-only carve-outs
#     (training-data/, docker/gemma4-trainer/, archive/state-db-residue-*,
#     wiki/*, vast-*.json) that are noise in an adopter repo.
#     Marker-guarded append-only, same shape as step 6's CLAUDE.md append:
#     never truncates an existing .gitignore, never appends a second block.
GITIGNORE_TEMPLATE="$SCRIPT_DIR/templates/.gitignore.template"
GITIGNORE_WRITTEN="false"
if [[ ! -f "$GITIGNORE_TEMPLATE" ]]; then
  echo "WARNING: loop-bootstrap/templates/.gitignore.template not found — skipping .gitignore install." >&2
else
  GITIGNORE_DST="$TARGET/.gitignore"
  if [[ "$DRY_RUN" == "true" ]]; then
    if grep -qxF "$GI_START_MARKER" "$GITIGNORE_DST" 2>/dev/null; then
      echo "[dry-run] would refresh the managed block in $GITIGNORE_DST"
    elif [[ -f "$GITIGNORE_DST" ]]; then
      echo "[dry-run] would append managed block to $GITIGNORE_DST"
    else
      echo "[dry-run] would create $GITIGNORE_DST with managed block"
    fi
  else
    # The managed block is replaced between its markers on every run; the
    # adopter's own rules before and after it are kept.
    rm -f "$PF_TMP/gitignore.old"
    [[ ! -f "$GITIGNORE_DST" ]] || cp "$GITIGNORE_DST" "$PF_TMP/gitignore.old"
    GI_RESULT="$(python3 "$ROOT_FILES_PY" block-apply "$GITIGNORE_DST" "$GI_START_MARKER" "$GI_END_MARKER" "$GITIGNORE_TEMPLATE")" || exit "$ROOT_FILES_EXIT"
    echo ".gitignore managed block: $GI_RESULT"
    [[ "$GI_RESULT" != replaced ]] || fx_keep_replaced .gitignore "$PF_TMP/gitignore.old"
    GITIGNORE_WRITTEN="true"
  fi
fi

# 21b. Ownership manifest (safe-installer A2). One record per file this run
#      wrote: path and the sha256 of the bytes now on disk (after the identifier
#      rewrite). Update and uninstall use it to tell the engine's files from
#      the user's and to notice a file the user has edited since. Carried over
#      from the previous manifest: entries for files that still exist and were
#      not written this run (an agent file the user kept, a file a newer engine
#      no longer ships). Not recorded: CLAUDE.md, settings.json, .gitignore
#      (merged, not owned), engine-install.json and config/state files, and
#      symlinks. No timestamp in the file, so a second run changes nothing.
# Saved originals are a safety net on this machine, not something to commit.
ORIG_DIR="$TARGET/.autonomous-team/adopted-originals"
if [[ "$DRY_RUN" != "true" && -d "$ORIG_DIR" && ! -e "$ORIG_DIR/.gitignore" && ! -L "$ORIG_DIR/.gitignore" ]]; then
  echo '*' > "$ORIG_DIR/.gitignore"
fi
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would write: $TARGET/$MANIFEST_REL"
else
  python3 - "$TARGET" "$MANIFEST_REL" "$MF_TSV" "$PF_PAYLOAD_FILE" "$PF_CREATED_FILE" "$PF_KEPT_FILE" "$REPO_ROOT" <<'MF_WRITE_PY'
import hashlib, json, os, sys, tempfile
target, rel_out, prev_tsv, payload, created, kept, engine = sys.argv[1:8]
def lines(p):
    return [l.rstrip("\n") for l in open(p) if l.strip()]
skip = {rel_out, ".autonomous-team/engine-install.json"}
entries = {}   # path -> (sha256, source, source_sha256)
for l in lines(prev_tsv):
    pth, sha, src, ssha = (l.split("\t") + ["", ""])[:4]
    full = os.path.join(target, pth)
    if os.path.isfile(full) and not os.path.islink(full):
        entries[pth] = (sha, src, ssha)
kept_set = set(lines(kept))
def sha_of(full):
    h = hashlib.sha256()
    with open(full, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()
def written(pth, src):
    full = os.path.join(target, pth)
    if pth in skip or pth in kept_set or not os.path.isfile(full) or os.path.islink(full):
        return
    sf = os.path.join(engine, src) if src else ""
    ssha = sha_of(sf) if src and os.path.isfile(sf) and not os.path.islink(sf) else ""
    entries[pth] = (sha_of(full), src if ssha else "", ssha)
for l in lines(payload):
    pth, src = (l.split("\t") + [""])[:2]
    written(pth, src)
for pth in lines(created):
    written(pth, "")
commit = None
try:
    commit = json.load(open(os.path.join(target, ".autonomous-team/engine-install.json"))).get("engine_commit")
except Exception:
    pass
def row(p):
    sha, src, ssha = entries[p]
    d = {"path": p, "sha256": sha}
    if ssha:
        d["source"] = src
        d["source_sha256"] = ssha
    return d
doc = {"schema": 1, "engine_commit": commit, "files": [row(p) for p in sorted(entries)]}
out = os.path.join(target, rel_out)
os.makedirs(os.path.dirname(out), exist_ok=True)
# Never write through a name an attacker could have planted: a fresh, exclusively
# created temp file in the same directory, then an atomic rename over the target
# (rename replaces a symlink at that name instead of following it).
fd, tmp = tempfile.mkstemp(dir=os.path.dirname(out), prefix=".engine-files.", suffix=".tmp")
try:
    with os.fdopen(fd, "w") as f:
        json.dump(doc, f, indent=1)
        f.write("\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, out)
except BaseException:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
print(f"Wrote {out} ({len(entries)} files)")
MF_WRITE_PY
fi

# 21d. Browser checks: asked once, at a terminal only, whether the project has
#      screens; on yes the browser server is merged into .mcp.json. Before 21a,
#      so that a .mcp.json it creates is part of the install. Never on a preview.
if [[ "$DRY_RUN" != "true" && -z "$PREVIEW_OF" && "$FX_PREVIEW_COPY" != true ]]; then
  python3 -I "$SCRIPT_DIR/../scripts/lib/browser_check.py" offer "$TARGET" "$FX_REAL_TARGET" \
    || echo "WARNING: browser checks were not set up; the install continues" >&2
fi

# 21a. What this installer created, for the commit: an ignore rule, the
#      person's or one that arrives later, cannot be written around without
#      opening their ignored files too, so these files are added by name with
#      `git add -f` (scripts/lib/add_installed.py). Name what a rule hides now.
if [[ "$DRY_RUN" != "true" ]]; then
  python3 "$ROOT_FILES_PY" record-created "$TARGET" "$MANIFEST_REL" "$FX_REAL_TARGET" || exit "$ROOT_FILES_EXIT"
  GI_HIDDEN="$(python3 "$ROOT_FILES_PY" hidden-files "$TARGET" "$MANIFEST_REL" "$FX_REAL_TARGET")" \
    || { GI_HIDDEN=""; echo "WARNING: could not check whether .gitignore hides installed files" >&2; }
  GI_OURS="$(grep -v '^yours: ' <<<"$GI_HIDDEN" || true)"
  GI_YOURS="$(sed -n 's/^yours: /  /p' <<<"$GI_HIDDEN")"
  if [[ -n "$GI_OURS" ]]; then
    echo "WARNING: an ignore rule hides these installed files, so 'git add -A' leaves them out:" >&2
    sed 's/^/  /' <<<"$GI_OURS" >&2
    echo "Run: python3 ${ENGINE_REL:+$ENGINE_REL/}scripts/lib/add_installed.py" >&2
    echo "It stages the files this installer created." >&2
  fi
  if [[ -n "$GI_YOURS" ]]; then
    echo "These files of yours were ignored before the install and stay out of git on purpose:" >&2
    printf '%s\n' "$GI_YOURS" >&2
  fi
fi

# 21c. CI pipeline for a repo that has none. Only when the target has no
#      .github/workflows/ entries at all: an existing workflow is the
#      customer's CI and is never touched, and once this file exists the
#      directory is non-empty, so an update never rewrites it. Deliberately not
#      recorded in the ownership manifest above: after it is written the file
#      belongs to the customer. Nothing is written when no test command can be
#      detected (a pipeline that ran nothing would pass trivially).
#      LOOP_BOOTSTRAP_CI_TIMEOUT_MINUTES overrides the 10 minute job limit.
CUSTOMER_CI_PY="$REPO_ROOT/scripts/lib/customer-ci-workflow.py"
# Not with two repositories: the code's tests run on the code repository, and the
# copy of the code in the plans repository must not get a pipeline of its own.
if grep -q '"code_repo"' "$TARGET/.autonomous-team/config.json" 2>/dev/null; then
  :
elif [[ -f "$CUSTOMER_CI_PY" ]]; then
  if [[ "$DRY_RUN" == "true" ]]; then
    if CI_WF_OUT="$(python3 "$CUSTOMER_CI_PY" "$TARGET" 2>&1 >/dev/null)"; then
      echo "[dry-run] would write: $TARGET/.github/workflows/fulcrumaxe-ci.yml"
    else
      echo "[dry-run] no CI workflow generated: ${CI_WF_OUT:-none}"
    fi
  else
    CI_WF_RC=0
    python3 "$CUSTOMER_CI_PY" "$TARGET" --write \
      --timeout-minutes "${LOOP_BOOTSTRAP_CI_TIMEOUT_MINUTES:-10}" || CI_WF_RC=$?
    case "$CI_WF_RC" in
      0|3|4) ;;
      *) echo "WARNING: CI workflow generation failed (exit $CI_WF_RC); install continues without it" >&2 ;;
    esac
  fi
fi

# 22. Post-install import-smoke-test (D#1890 Spec §1.6, §1.8) — verify the
#     derived payload actually starts instead of printing "Bootstrap
#     complete" over a broken install, which is what this script did before
#     this PR: it exited 0 and printed "Bootstrap complete" over an install
#     whose fx_engine/server.py could not import (D#1890 body). Fails loudly
#     and non-zero, naming the failed import on stderr, rather than leaving
#     the adopter to discover it themselves on their first real command.
if [[ "$DRY_RUN" != "true" ]]; then
  if [[ -n "$SIMULATE_MISSING" ]]; then
    echo "[test-only] --simulate-missing: removing $TARGET/$SIMULATE_MISSING"
    rm -rf "${TARGET:?}/${SIMULATE_MISSING:?}"
  fi
  echo ""
  echo "==> verifying the installed backend imports"
  # PYTHONDONTWRITEBYTECODE: this check must not itself break the
  # idempotency this script documents at the top ("re-running on an
  # already-bootstrapped repo produces no diff") — without it, each
  # `import fx_engine.server` here writes fresh __pycache__/*.pyc files whose
  # bytes are not stable run-to-run, so a second bootstrap looks like it
  # changed files it didn't.
  SMOKE_ENV=()
  # Layout 2: say where the project and the engine are, since the stage is no git repo.
  [[ "$LAYOUT" == "2" ]] && SMOKE_ENV=(FX_PROJECT_ROOT="$TARGET" FX_LAYOUT=2 FX_ENGINE_DIR="$TARGET/$ENGINE_REL")
  # An update's project.json names the project's real state folder. The check must not
  # touch it (and the stage is not its owner), so for the check it names a scratch one.
  SMOKE_PJ="$TARGET/.autonomous-team/project.json"
  SMOKE_STATE="${FX_STAGE_BASE:-}/state"
  # An update's preview is such a case too: it must leave the records as they are.
  if [[ ( "$LAYOUT" == "2" || "${FX_PREVIEW_COPY:-}" == true ) && -n "$FX_STAGE_BASE" && -f "$SMOKE_PJ" && ! -L "$SMOKE_PJ" ]]; then
    cp -p "$SMOKE_PJ" "$FX_STAGE_BASE/project.json.saved"
    python3 -c '
import json, sys
path, state = sys.argv[1:]
try:
    doc = json.load(open(path))
    if "state_dir" in doc:
        doc["state_dir"] = state
        json.dump(doc, open(path, "w"))
except (OSError, ValueError, TypeError):
    pass
' "$SMOKE_PJ" "$SMOKE_STATE"
  fi
  [[ ( "$LAYOUT" == "2" || "${FX_PREVIEW_COPY:-}" == true ) && -n "$FX_STAGE_BASE" ]] && SMOKE_ENV+=(AUTONOMOUS_TEAM_STATE_DIR="$SMOKE_STATE")
  if IMPORT_ERR=$(cd "$(fx_eng)" && env ${SMOKE_ENV[@]+"${SMOKE_ENV[@]}"} PYTHONDONTWRITEBYTECODE=1 python3 -c "import fx_engine.server" 2>&1 >/dev/null); then
    echo "OK: fx_engine.server imports cleanly in the installed target."
  else
    echo "ERROR: installed backend failed to import — the install is broken:" >&2
    echo "$IMPORT_ERR" >&2
    echo "Bootstrap did NOT complete successfully." >&2
    exit 1
  fi
  [[ ! -f "${FX_STAGE_BASE:-/nonexistent}/project.json.saved" ]] || cp -p "$FX_STAGE_BASE/project.json.saved" "$SMOKE_PJ"
fi

# Commit: the smoke test passed on the stage, so move the changed files into
# the real target. On a dry run nothing was staged and there is nothing to do.
if [[ "$DRY_RUN" != "true" ]]; then
  echo ""
  echo "==> committing the staged install to $FX_REAL_TARGET"
  fx_commit_stage
  TARGET="$FX_REAL_TARGET"
  if [[ "$MIGRATE" == "true" ]]; then
    echo ""
    echo "==> moving the layout 1 files to layout 2"
    python3 "$SCRIPT_DIR/migrate_layout.py" finish "$TARGET" "$MIG_TMP/plan.json" || exit $?
  fi
fi

# Seed the engine's memories into the user's own Claude project memory for the
# final checkout path. Merge only: missing files are added, nothing the engine
# has learned there is touched. Never writes inside the repo.
echo ""
echo "==> seeding memories into $MEMORY_DEST"
if [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would seed $(fx_eng)/$MEMORY_SEED_REL into $MEMORY_DEST (missing files only)"
else
  # What the previous install shipped, for an install that has no record of the
  # notes it wrote: the old manifest, read before this run replaced it.
  awk -F'\t' '("/" $1) ~ /\/templates\/memory-seed\/[^\/]+\.md$/ { n=$1; sub(/.*\//, "", n); print $2 "  " n }' \
    "$MF_TSV" > "$PF_TMP/old-seeds" 2>/dev/null || :
  bash "$(fx_eng)/scripts/seed-memories.sh" --repo "$TARGET" --seeds "$(fx_eng)/$MEMORY_SEED_REL" \
    --previous "$PF_TMP/old-seeds" \
    || echo "warn: memory seeding failed; it will be retried at the next engine start" >&2
fi

# Post-commit steps: these act on GitHub through scripts that are now in the
# real target, so they run only once the install is in place.

# 13. GitHub labels bootstrap (C3): scripts/bootstrap-github-labels.sh is
#     already installed by the BOOTSTRAP_PATHS loop above (step 2), as part
#     of the derived scripts/ tree.

# Run labels bootstrap if we have a gh token and the repo is resolvable
if [[ "$DRY_RUN" != "true" ]]; then
  RESOLVED_REPO="$TARGET_REPO"
  if [[ -f "$TARGET/.autonomous-team/project.json" ]]; then
    PJ_REPO=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('repo', ''))
" "$TARGET/.autonomous-team/project.json" 2>/dev/null || echo "")
    if [[ -n "$PJ_REPO" ]]; then
      RESOLVED_REPO="$PJ_REPO"
    fi
  fi
  # RESOLVED_REPO may have just been overridden from project.json, a file
  # this script doesn't control the contents of -- --repo itself was
  # already validated against this same shape above, but an override from
  # the file was not. Run it through the same check rather than handing an
  # unvalidated string to a `gh` write (confused-deputy shape, CWE-20/441).
  if [[ -n "$RESOLVED_REPO" ]] && [[ ! "$RESOLVED_REPO" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "ERROR: repo slug resolved from $TARGET/.autonomous-team/project.json is malformed: $RESOLVED_REPO" >&2
    echo "       Expected OWNER/NAME, same format as --repo. Fix project.json's 'repo' field and re-run." >&2
    exit 1
  fi
  if [[ -n "$RESOLVED_REPO" ]] && command -v gh >/dev/null 2>&1 && [[ -f "$(fx_eng)/scripts/bootstrap-github-labels.sh" ]]; then
    echo ""
    echo "==> Creating GitHub labels for $RESOLVED_REPO"
    _LABELS_RC=0
    bash "$(fx_eng)/scripts/bootstrap-github-labels.sh" --repo "$RESOLVED_REPO" 2>/dev/null || _LABELS_RC=$?
    if [[ "$_LABELS_RC" -eq 0 ]]; then
      echo "Labels created."
    elif [[ "$_LABELS_RC" -eq 3 ]]; then
      echo "Labels created."
      echo "Warning: GitHub Discussions could not be turned on (admin rights needed). By hand: gh api -X PATCH repos/$RESOLVED_REPO -F has_discussions=true"
    else
      echo "Warning: label creation failed (no gh token? labels can be created later with: bash scripts/bootstrap-github-labels.sh)"
    fi
  else
    echo ""
    echo "Note: GitHub labels not created (gh not available or repo unclear)."
    echo "      Run manually: cd $TARGET && bash scripts/bootstrap-github-labels.sh"
  fi
fi

# 17. Team-log Issue auto-create (I4).
#     Creates the first team-log Issue in the target repo so the loop can post
#     to it immediately after bootstrap. Skipped when:
#       - BOOTSTRAP_SKIP_TEAMLOG=1 env var is set
#       - gh CLI is not available
#       - team-log label doesn't exist yet in the target repo
#       - an open team-log issue already exists
#
#     Depends on the GitHub labels bootstrap step above having run first.
if [[ "${BOOTSTRAP_SKIP_TEAMLOG:-}" == "1" ]]; then
  echo "[=] BOOTSTRAP_SKIP_TEAMLOG=1 — skipping team-log Issue creation"
elif [[ "$DRY_RUN" == "true" ]]; then
  echo "[dry-run] would check for and create team-log Issue in $TARGET_REPO"
elif ! command -v gh >/dev/null 2>&1; then
  echo "[=] gh CLI not available — skipping team-log Issue creation (run manually: bash scripts/rotate-team-log.sh current)"
elif [[ -f "$(fx_eng)/scripts/rotate-team-log.sh" ]]; then
  RESOLVED_TEAMLOG_REPO="$TARGET_REPO"
  if [[ -f "$TARGET/.autonomous-team/project.json" ]]; then
    PJ_REPO2=$(python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
print(d.get('repo', ''))
" "$TARGET/.autonomous-team/project.json" 2>/dev/null || echo "")
    if [[ -n "$PJ_REPO2" ]]; then
      RESOLVED_TEAMLOG_REPO="$PJ_REPO2"
    fi
  fi
  # Same rule as RESOLVED_REPO above: a value overridden from project.json
  # -- a file this script doesn't control the contents of -- goes through
  # the same OWNER/NAME check --repo itself was already validated against,
  # rather than reaching a `gh` read unvalidated.
  if [[ -n "$RESOLVED_TEAMLOG_REPO" ]] && [[ ! "$RESOLVED_TEAMLOG_REPO" =~ ^[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+$ ]]; then
    echo "ERROR: repo slug resolved from $TARGET/.autonomous-team/project.json is malformed: $RESOLVED_TEAMLOG_REPO" >&2
    echo "       Expected OWNER/NAME, same format as --repo. Fix project.json's 'repo' field and re-run." >&2
    exit 1
  fi
  # Check if team-log label exists
  if gh label list --repo "$RESOLVED_TEAMLOG_REPO" --json name --jq '.[].name' 2>/dev/null | grep -q "^team-log$"; then
    # Check if open team-log issue already exists
    EXISTING_LOG=$(gh issue list --repo "$RESOLVED_TEAMLOG_REPO" --label team-log --state open --json number --jq '.[0].number' 2>/dev/null || echo "")
    if [[ -z "$EXISTING_LOG" || "$EXISTING_LOG" == "null" ]]; then
      echo ""
      echo "==> Creating initial team-log Issue in $RESOLVED_TEAMLOG_REPO"
      ROTATE_LOG_OUT=$(bash "$(fx_eng)/scripts/rotate-team-log.sh" current 2>&1) || true
      echo "Team-log Issue: $ROTATE_LOG_OUT"
    else
      echo "[=] Team-log Issue #$EXISTING_LOG already exists — skipping"
    fi
  else
    echo "[=] team-log label not found in $RESOLVED_TEAMLOG_REPO — skipping team-log Issue creation"
    echo "      Run after labels are created: bash scripts/rotate-team-log.sh current"
  fi
else
  echo "[=] scripts/rotate-team-log.sh not installed — skipping team-log Issue creation"
fi

echo ""
LAYOUT_CMD_PREFIX=""; [[ "$LAYOUT" == "2" ]] && LAYOUT_CMD_PREFIX="fx-"
echo "Bootstrap complete."
if [[ "$GITIGNORE_WRITTEN" == "true" ]]; then
  echo "  .gitignore installed — review the managed block and commit it."
fi
if [[ "$PF_IS_UPDATE" == "true" ]]; then
  echo "  This was an update: commit its changes before the next start-the-day, which stops"
  echo "  on uncommitted changes to the engine's scripts and agent files."
fi
echo ""
echo "Next steps:"
echo "  cd $TARGET"
echo "  bash ${ENGINE_REL:+$ENGINE_REL/}scripts/coldstart-project.sh $TARGET <project-name>   # sets up state dir"
echo "  # Edit .autonomous-team/project.json to set repo, language, hub_files"
echo "  # If GitHub labels were not created automatically:"
echo "  #   bash ${ENGINE_REL:+$ENGINE_REL/}scripts/bootstrap-github-labels.sh"
echo "  bash ${ENGINE_REL:+$ENGINE_REL/}scripts/setup-deps.sh    # install Python dependencies — not run automatically by this bootstrap"
for BOOTSTRAP_DEP_DIR in dashboard ts-backend tui; do
  if [[ -f "$TARGET/$BOOTSTRAP_DEP_DIR/package.json" ]]; then
    if [[ "$BOOTSTRAP_DEP_DIR" == "ts-backend" ]] && ! command -v bun >/dev/null 2>&1; then
      echo "  # ts-backend/: skipped (TypeScript backend; bun not installed)"
    elif [[ "$BOOTSTRAP_DEP_DIR" == "ts-backend" && -f "$TARGET/$BOOTSTRAP_DEP_DIR/bun.lock" ]]; then
      echo "  (cd $BOOTSTRAP_DEP_DIR && bun install)   # install Node dependencies — not run automatically by this bootstrap"
    else
      echo "  (cd $BOOTSTRAP_DEP_DIR && npm install)   # install Node dependencies — not run automatically by this bootstrap"
    fi
  fi
done
echo "  claude"
echo "  # Then in Claude Code: /${LAYOUT_CMD_PREFIX}start-the-day"
# An update of a project that was set up before state folders had an owner: say now what
# the next start would stop on, with the command.
if [[ "$LAYOUT" == "2" && "$DRY_RUN" != "true" && -f "$TARGET/$ENGINE_REL/fx_engine/state_owner.py" ]]; then
  env -u AUTONOMOUS_TEAM_STATE_DIR PYTHONDONTWRITEBYTECODE=1 python3 "$TARGET/$ENGINE_REL/fx_engine/state_owner.py" advise || true
fi
# SubagentStop hook is now auto-registered in $TARGET/.claude/settings.json by step 9.
