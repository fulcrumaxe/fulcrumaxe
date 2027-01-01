#!/usr/bin/env bash
# scripts/install-sandbox-hook.sh
#
# Idempotent installer: registers sandbox hooks in THIS PROJECT's own
# .claude/settings.json — never the user-global ~/.claude/settings.json.
# Registered commands use $CLAUDE_PROJECT_DIR (expanded by Claude Code at
# hook-invocation time, not by this installer) so the same repo cloned to
# two different paths, or two different projects on one machine, never
# clobber each other's registration.
#
# PreToolUse hooks (hooks/sandbox.py) — matchers: Bash, Edit, Write,
#   NotebookEdit, Agent, EnterWorktree.
#   Blocks sub-agents from writing outside worktrees, merging PRs, posting gh
#   api mutations, spawning child agents, and (D#2050) entering a different
#   worktree-pinned agent's worktree.
#
# SubagentStop hook (hooks/subagent_stop_dial_audit.py) — defense-in-depth.
#   Scans each completed subagent transcript for Agent() calls from worktree
#   CWDs and emits audit rows if any are found (catches cases where the
#   PreToolUse hook silently failed to fire).
#
# Usage: bash scripts/install-sandbox-hook.sh [--local]   (run once per project)
# Prints "installed" or "already installed" as appropriate.
#
# --local registers into .claude/settings.local.json (gitignored, merged over
# settings.json by Claude Code) instead of the tracked .claude/settings.json.
# start-the-day's self-heal uses it so an automated fix-up never leaves an
# uncommitted edit to tracked config in the live checkout (the divergence
# check halts on that). The default (tracked file) is for coldstart/operators,
# who commit the result.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# The hooks are the engine's files; the settings are the project's, which in
# layout 2 is two levels above the engine.
# shellcheck source=scripts/lib/project-root.sh
source "$REPO_ROOT/scripts/lib/project-root.sh" || exit 1
OWN_ROOT="$(fx_own_project_root)" || exit 1
# Where this engine sits inside the project, from where this script is: a
# layout 1 project may have a .fulcrumaxe/engine folder of its own making.
case "$(readlink -f "$REPO_ROOT")" in
  */.fulcrumaxe/engine) ENGINE_REL=".fulcrumaxe/engine/" ;;
  *) ENGINE_REL="" ;;
esac
HOOK_SCRIPT="$REPO_ROOT/hooks/sandbox.py"
STOP_HOOK_SCRIPT="$REPO_ROOT/hooks/subagent_stop_dial_audit.py"
SETTINGS_FILE="$OWN_ROOT/.claude/settings.json"
# In --local mode the tracked file is read (never written) so the overlay adds
# only what the tracked file does not already register.
TRACKED_FILE=""
for _arg in "$@"; do
  case "$_arg" in
    --local) SETTINGS_FILE="$OWN_ROOT/.claude/settings.local.json"; TRACKED_FILE="$OWN_ROOT/.claude/settings.json" ;;
    *) echo "install-sandbox-hook.sh: unknown argument: $_arg" >&2; exit 1 ;;
  esac
done

if [[ ! -f "$HOOK_SCRIPT" ]]; then
  echo "ERROR: hook script not found at $HOOK_SCRIPT" >&2
  exit 1
fi

if [[ ! -f "$STOP_HOOK_SCRIPT" ]]; then
  echo "ERROR: SubagentStop hook not found at $STOP_HOOK_SCRIPT" >&2
  exit 1
fi

# Ensure the project's .claude directory exists
mkdir -p "$(dirname "$SETTINGS_FILE")"

# Create settings.json if it doesn't exist
if [[ ! -f "$SETTINGS_FILE" ]]; then
  echo '{}' > "$SETTINGS_FILE"
fi

# Use Python to update settings.json atomically and idempotently.
#
# The commands written below use the LITERAL string $CLAUDE_PROJECT_DIR —
# Claude Code expands it at hook-invocation time, not this installer. Do
# not f-string/interpolate an actual filesystem path in here; that is
# exactly the bug this script exists to fix.
python3 - "$SETTINGS_FILE" "$OWN_ROOT" "$TRACKED_FILE" "$ENGINE_REL" <<'PYEOF'
import json
import sys
import os
import tempfile

settings_path = sys.argv[1]
repo_root = os.path.realpath(sys.argv[2])
tracked_path = sys.argv[3] if len(sys.argv) > 3 else ""
tracked_settings = {}
if tracked_path and os.path.isfile(tracked_path):
    try:
        with open(tracked_path, "r") as f:
            tracked_settings = json.load(f)
    except (OSError, ValueError):
        tracked_settings = {}

with open(settings_path, "r") as f:
    settings = json.load(f)

# -----------------------------------------------------------------------
# Part 1: PreToolUse entries, one per matcher below
# -----------------------------------------------------------------------

# Claude Code's PreToolUse schema:
#   { "matcher": "<ToolName>", "hooks": [{"type": "command", "command": "..."}] }
# A flat {"matcher","command"} shape is rejected with "hooks: Expected array".
hooks = settings.setdefault("hooks", {})
pre_tool_use = hooks.setdefault("PreToolUse", [])

# Where the engine sits inside the project: "" (layout 1) or the layout 2 folder.
engine_rel = sys.argv[4]

def _command(script):
    """(the form written, every form accepted). The quoted one is written, as bootstrap.sh does."""
    bare = f"python3 $CLAUDE_PROJECT_DIR/{engine_rel}{script}"
    quoted = f'python3 "$CLAUDE_PROJECT_DIR/{engine_rel}{script}"'
    return quoted, (bare, quoted)

# Unquoted, a command breaks only where the project's path has a space. Only
# there is an entry that is already present rewritten for its quotes.
spaced_path = any(c.isspace() for c in sys.argv[2] + repo_root)

def _needs_rewrite(cmd, forms, legacy_is_ours):
    """True for the old absolute-path form, and for the unquoted form where it cannot work."""
    return legacy_is_ours(cmd) or (spaced_path and cmd == forms[0])

hook_command, _HOOK_FORMS = _command("hooks/sandbox.py")
_HOOK_LEGACY_SUFFIX = "/hooks/sandbox.py"

# Agent was added in D#1136; EnterWorktree in D#2050; NotebookEdit later.
# Existing installs may be missing any of them. This is also the allowlist of matchers we are ever
# willing to rewrite or upgrade in place — an entry for any other matcher
# (e.g. "Read") is never ours to touch, even if its command happens to end
# in /hooks/sandbox.py.
required_matchers = {"Bash", "Edit", "Write", "NotebookEdit", "Agent", "EnterWorktree"}

def _legacy_path_is_ours(cmd):
    """True only for the old absolute-path form THIS repo's installer used
    to write (pre-D#1814) -- i.e. 'python3 <abs-path>/hooks/sandbox.py'
    where <abs-path> resolves under this repo's own root. Never matches an
    unrelated tool's hook that happens to share the file name."""
    if not isinstance(cmd, str):
        return False
    if not cmd.startswith("python3 ") or not cmd.endswith(_HOOK_LEGACY_SUFFIX):
        return False
    candidate = os.path.realpath(cmd[len("python3 "):].strip())
    return candidate == os.path.join(repo_root, engine_rel + "hooks/sandbox.py")

def _is_our_hook_command(cmd):
    """True for both the current $CLAUDE_PROJECT_DIR form and the old
    absolute-path form this installer used to write (pre-D#1814)."""
    if not isinstance(cmd, str):
        return False
    if cmd in _HOOK_FORMS:
        return True
    return _legacy_path_is_ours(cmd)

def _entry_has_our_hook(entry):
    if not isinstance(entry, dict):
        return False
    # New schema: hooks is a list of {type, command}
    for h in entry.get("hooks", []) or []:
        if isinstance(h, dict) and _is_our_hook_command(h.get("command")):
            return True
    # Legacy flat schema (pre-fix) — count as installed so we can rewrite later
    return _is_our_hook_command(entry.get("command"))

# Check which matchers already have our hook
installed_matchers = set()
for entry in pre_tool_use:
    if not isinstance(entry, dict):
        continue
    matcher = entry.get("matcher", "")
    if matcher in required_matchers and _entry_has_our_hook(entry):
        installed_matchers.add(matcher)

# --local: matchers the tracked file already registers are not duplicated here.
# Same rule as scripts/audit-registered-hooks.sh (sandbox_matchers_in): the
# matcher must be a plain list ([A-Za-z0-9_, |-], split on | or , and trimmed;
# a regex-style matcher counts for nothing) and the command must be exactly
# what _is_our_hook_command accepts, so 'echo ...sandbox.py' or
# '...sandbox.py || true' do not count as registered.
import re
_MATCHER_OK = re.compile(r"^[A-Za-z0-9_, |-]+$")

def _tracked_matchers(entry):
    matcher = entry.get("matcher", "")
    if not isinstance(matcher, str) or not _MATCHER_OK.match(matcher):
        return []
    return [m.strip() for m in re.split(r"[|,]", matcher) if m.strip()]

if tracked_settings:
    for entry in (tracked_settings.get("hooks", {}) or {}).get("PreToolUse", []) or []:
        if not isinstance(entry, dict) or not _entry_has_our_hook(entry):
            continue
        for m in _tracked_matchers(entry):
            if m in required_matchers:
                installed_matchers.add(m)

missing_matchers = required_matchers - installed_matchers

# Rewrite any legacy flat entries we previously wrote into the proper shape.
# Restricted to matchers we manage -- never touches an entry for a matcher
# outside required_matchers, even if its command matches by coincidence.
rewrote_legacy = False
for i, entry in enumerate(list(pre_tool_use)):
    if not isinstance(entry, dict):
        continue
    if entry.get("matcher", "") not in required_matchers:
        continue
    if "command" in entry and "hooks" not in entry and _is_our_hook_command(entry.get("command")):
        command = entry["command"]
        pre_tool_use[i] = {
            "matcher": entry.get("matcher", ""),
            "hooks": [{"type": "command", "command": hook_command
                       if _needs_rewrite(command, _HOOK_FORMS, _legacy_path_is_ours) else command}],
        }
        rewrote_legacy = True

# Upgrade any new-schema entries still carrying the legacy absolute-path
# command (or, in a path with a space, the unquoted one), in place. Any other
# command stays as the project wrote it. Same matcher restriction as above.
for entry in pre_tool_use:
    if not isinstance(entry, dict):
        continue
    if entry.get("matcher", "") not in required_matchers:
        continue
    for h in entry.get("hooks", []) or []:
        if isinstance(h, dict) and _needs_rewrite(h.get("command"), _HOOK_FORMS, _legacy_path_is_ours):
            h["command"] = hook_command
            rewrote_legacy = True

# Add entries for any missing matchers
for tool_name in sorted(missing_matchers):
    pre_tool_use.append({
        "matcher": tool_name,
        "hooks": [{"type": "command", "command": hook_command}],
    })

# -----------------------------------------------------------------------
# Part 2: SubagentStop hook (hooks/subagent_stop_dial_audit.py)
# -----------------------------------------------------------------------

subagent_stop = hooks.setdefault("SubagentStop", [])
# Exit 2 from this hook means "do not stop", which is also what python returns
# for a missing file: the path must carry the engine folder.
stop_hook_command, _STOP_FORMS = _command("hooks/subagent_stop_dial_audit.py")
_STOP_HOOK_LEGACY_SUFFIX = "/hooks/subagent_stop_dial_audit.py"

def _legacy_stop_path_is_ours(cmd):
    if not isinstance(cmd, str):
        return False
    if not cmd.startswith("python3 ") or not cmd.endswith(_STOP_HOOK_LEGACY_SUFFIX):
        return False
    candidate = os.path.realpath(cmd[len("python3 "):].strip())
    return candidate == os.path.join(repo_root, engine_rel + "hooks/subagent_stop_dial_audit.py")

def _is_our_stop_hook_command(cmd):
    if not isinstance(cmd, str):
        return False
    if cmd in _STOP_FORMS:
        return True
    return _legacy_stop_path_is_ours(cmd)

def _stop_hook_installed():
    tracked_stop = (tracked_settings.get("hooks", {}) or {}).get("SubagentStop", []) if tracked_settings else []
    for entry in list(subagent_stop) + list(tracked_stop or []):
        if not isinstance(entry, dict):
            continue
        for h in entry.get("hooks", []) or []:
            if isinstance(h, dict) and _is_our_stop_hook_command(h.get("command")):
                return True
        # Legacy flat
        if _is_our_stop_hook_command(entry.get("command")):
            return True
    return False

# Upgrade any new-schema entries still carrying the legacy absolute-path
# stop-hook command to the $CLAUDE_PROJECT_DIR form, in place. The
# repo-root gate in _is_our_stop_hook_command is what keeps this from
# ever touching an unrelated tool's SubagentStop entry.
upgraded_stop_hook = False
for entry in subagent_stop:
    if not isinstance(entry, dict):
        continue
    for h in entry.get("hooks", []) or []:
        if isinstance(h, dict) and _needs_rewrite(h.get("command"), _STOP_FORMS, _legacy_stop_path_is_ours):
            h["command"] = stop_hook_command
            upgraded_stop_hook = True

added_stop_hook = False
if not _stop_hook_installed():
    subagent_stop.append({
        "matcher": "",
        "hooks": [{"type": "command", "command": stop_hook_command}],
    })
    added_stop_hook = True

# -----------------------------------------------------------------------
# Write back
# -----------------------------------------------------------------------

unquoted = sum(
    1
    for source in (settings, tracked_settings)
    for event in ("PreToolUse", "SubagentStop")
    for entry in (source.get("hooks", {}) or {}).get(event, []) or []
    if isinstance(entry, dict)
    for h in entry.get("hooks", []) or []
    if isinstance(h, dict) and h.get("command") in (_HOOK_FORMS[0], _STOP_FORMS[0])
)
if unquoted:
    print(f"note: {unquoted} hook command(s) use an unquoted $CLAUDE_PROJECT_DIR; " + (
        "this project's path has a space, so they do not run: add the quotes" if spaced_path
        else "left as written"))

if not missing_matchers and not rewrote_legacy and not added_stop_hook and not upgraded_stop_hook:
    print("already installed")
    sys.exit(0)

# Write via mkstemp (unpredictable name, created O_EXCL with mode 0600) so a
# symlink pre-planted at a predictable ".tmp" path by another local user
# can't be followed by the write. .claude/ is not guaranteed to be
# user-only-writable the way the old ~/.claude was.
settings_dir = os.path.dirname(settings_path) or "."
fd, tmp_path = tempfile.mkstemp(prefix=".settings.json.", suffix=".tmp", dir=settings_dir)
try:
    with os.fdopen(fd, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.chmod(tmp_path, 0o644)
    os.replace(tmp_path, settings_path)
except BaseException:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
print("installed")
PYEOF

# ---------------------------------------------------------------------------
# Read-only warning: a pre-existing GLOBAL sandbox registration this
# installer did not write. We never modify $HOME/.claude/settings.json —
# cleanup there is a documented operator step (wiki/Sub-Agent-Sandbox.md,
# "Cleaning up a pre-existing global registration"). This check never
# changes the installer's exit code.
# ---------------------------------------------------------------------------
GLOBAL_SETTINGS="$HOME/.claude/settings.json"
if [[ -f "$GLOBAL_SETTINGS" ]]; then
  python3 - "$GLOBAL_SETTINGS" <<'PYEOF' || true
import json
import sys

path = sys.argv[1]
try:
    with open(path, "r") as f:
        settings = json.load(f)
except (OSError, json.JSONDecodeError):
    sys.exit(0)

offenders = []
for entry in settings.get("hooks", {}).get("PreToolUse", []) or []:
    if not isinstance(entry, dict):
        continue
    matcher = entry.get("matcher", "")
    for h in entry.get("hooks", []) or []:
        cmd = h.get("command") if isinstance(h, dict) else None
        if isinstance(cmd, str) and cmd.endswith("/hooks/sandbox.py"):
            offenders.append((matcher, cmd))
    cmd = entry.get("command")
    if isinstance(cmd, str) and cmd.endswith("/hooks/sandbox.py"):
        offenders.append((matcher, cmd))

if offenders:
    print(f"WARNING: {path} has a pre-existing global sandbox registration", file=sys.stderr)
    print("this installer did not write and will not modify:", file=sys.stderr)
    for matcher, cmd in offenders:
        print(f"  matcher={matcher!r} command={cmd!r}", file=sys.stderr)
    print("", file=sys.stderr)
    print(f"Remediation (manual, operator step — not automated):", file=sys.stderr)
    print(f"  Remove the entries above from {path} by hand, one matcher at a", file=sys.stderr)
    print("  time. Before removing an entry, confirm the project it points at", file=sys.stderr)
    print("  already has an equivalent project-local registration for that", file=sys.stderr)
    print("  matcher (re-run this installer from that project's root — it", file=sys.stderr)
    print("  prints 'already installed' if so). The Agent matcher is the one", file=sys.stderr)
    print("  most likely to be missing locally: removing a global Agent entry", file=sys.stderr)
    print("  with nothing project-local to replace it drops that project's", file=sys.stderr)
    print("  only sub-agent spawn gate.", file=sys.stderr)
PYEOF
fi
