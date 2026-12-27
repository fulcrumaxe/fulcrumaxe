#!/usr/bin/env python3
"""hooks/sandbox.py

PreToolUse hook — sub-agent filesystem and merge-action sandbox.

Reads a JSON tool-call object from stdin:
  {"tool_name": "Bash"|"Edit"|"Write"|"NotebookEdit", "tool_input": {...}, "cwd": "..."}

Exits 0 (allow) or 2 (block, Claude Code surfaces stderr as the rejection message).

Telemetry: every decision is appended as a JSON line to
  .autonomous-team/hook-events/blocks-YYYY-MM-DD.jsonl
  Allow decisions are sampled at 10%; blocks are always written.
  Every line is serialised through _telemetry_line(), which scrubs spawn tags
  via hooks/spawn_tag_redaction.py (D#1959) — this log records agent prompts,
  and agents read this log. Secrets the shared filter recognises are masked
  first (hooks/log_redaction.py).

Install:
  bash scripts/install-sandbox-hook.sh
"""

from __future__ import annotations

import json
import os
import random
import sys
import traceback
from datetime import date
from pathlib import Path

# ---------------------------------------------------------------------------
# Bootstrap: make hooks/ importable when invoked directly as a script
# ---------------------------------------------------------------------------

_REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_REPO_ROOT))

from hooks.repo_root import project_state_root  # noqa: E402
from hooks.sandbox_rules import (  # noqa: E402
    Decision,
    _GH_API_GRAPHQL_MUTATION,
    _extract_graphql_mutation_names,
    check_claude_spawn,
    classify_agent_spawn,
    classify_bash,
    classify_cwd,
    classify_git_rm,
    classify_path_write,
    has_unvettable_span,
    is_foreign_self_governed,
    is_head_flipping_git_invocation,
    is_real_git_rm_invocation,
    is_worktree,
)
from hooks.background_rules import classify_background  # noqa: E402
from hooks.enter_worktree_rule import classify_enter_worktree  # noqa: E402
from hooks.payload_shape import default_state_dir, record_payload_shape  # noqa: E402
from hooks.spawn_tag_redaction import redact_spawn_tags  # noqa: E402

try:
    from hooks.log_redaction import clean as _clean  # noqa: E402
except Exception:  # no filter, no command text; the decisions below do not depend on it
    def _clean(text: object, limit: int | None = None) -> str:
        return "[command text not recorded: the secret filter failed]"[:limit]

# ---------------------------------------------------------------------------
# Telemetry
# ---------------------------------------------------------------------------

_TELEMETRY_DIR = project_state_root(__file__) /".autonomous-team" / "hook-events"
_ALLOW_SAMPLE_RATE = 0.10  # 10% of allow decisions are logged


def _owner_only(path: str, flags: int) -> int:
    """open()'s opener: a log made here can be read by its owner alone."""
    return os.open(path, flags, 0o600)


def _telemetry_line(entry: dict) -> str:
    """Serialise one telemetry row, with spawn tags scrubbed (D#1959).

    Every writer below goes through this instead of calling json.dumps
    directly, so the property is structural rather than a rule each new writer
    has to remember. There are eight of them today and the fields carrying
    agent-authored text differ across them — command, command_or_path,
    attempted_call, attempted_target, reason, matched_pattern — so scrubbing
    per field would be eight chances to miss one, and a ninth every time a
    writer is added.

    Redacting the serialised line rather than each field is safe in both
    directions. The tag prefix and a canonical id are plain ASCII with nothing
    JSON escapes, so the pattern still matches inside the encoded string; and
    the replacement introduces no quote or backslash, so the line stays valid
    JSON. It also catches ids in fields nobody thought of as prompt-bearing.

    Running after the writers' [:300]/[:500] truncation is deliberate too: an
    id the truncation cut in half is already too short to be canonical, so no
    extractor takes it, and redacting what survives is the whole job.

    Secrets are the other way round (half a token is still half a token), so the
    writers filter with _clean(text, limit) before they cut; every text field
    goes through it again here, for the ones that are not cut.
    """
    entry = {
        key: value if key in _FIXED_FIELDS or not isinstance(value, str) else _clean(value)
        for key, value in entry.items()
    }
    return redact_spawn_tags(json.dumps(entry)) + "\n"


# Set by this hook itself, never from the caller's text.
_FIXED_FIELDS = frozenset({"ts", "tool", "decision", "kind", "tier", "block_reason", "worktree_id"})


def _write_telemetry(
    tool: str,
    decision: Decision,
    cwd: str,
    command_or_path: object,  # a tool input goes in whole, never as text
    worktree_id: str | None,
) -> None:
    """Append one JSON line to the daily telemetry file.

    Never raises — telemetry failure must not affect the hook decision.
    """
    try:
        if decision.allow and random.random() > _ALLOW_SAMPLE_RATE:
            return  # Skip most allow decisions to limit volume

        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"

        entry = {
            "ts": __import__("datetime").datetime.now(__import__("datetime").timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": tool,
            "decision": "allow" if decision.allow else "block",
            "reason": decision.reason,
            "cwd": cwd,
            "command_or_path": _clean(command_or_path, 500),  # filtered, then cut
            "worktree_id": worktree_id,
        }
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(_telemetry_line(entry))
    except Exception:
        pass  # Swallow all telemetry errors


# ---------------------------------------------------------------------------
# Main hook logic
# ---------------------------------------------------------------------------


def _allow(tool: str, cwd: str, command_or_path: object, worktree_id: str | None) -> None:
    """Exit 0 — tool call is allowed."""
    _write_telemetry(tool, Decision(allow=True, reason=""), cwd, command_or_path, worktree_id)
    sys.exit(0)


def _block(tool: str, cwd: str, command_or_path: object, worktree_id: str | None, reason: str) -> None:
    """Exit 2 — tool call is blocked.  Claude Code surfaces stderr as the rejection message.

    D#2246: the old message ended with "Do not retry this operation" and
    nothing else — sound advice against respelling the same call, but no
    help for an agent that hit this after its cwd had drifted outside the
    worktree, since every absolute path it might use to get back is itself
    a path token. `Recovery:` below names the two things that actually work.
    """
    _write_telemetry(tool, Decision(allow=False, reason=reason), cwd, command_or_path, worktree_id)
    full_msg = (
        f"blocked by sandbox: {reason}\n"
        f"tool={tool} cwd={cwd}\n"
        "Recovery: this worktree is writable; the parent checkout is not. Put scratch files "
        "under /tmp (T=$(mktemp -d)), and use a relative `cd ../../..` to read the main "
        "checkout (a write there is refused however it is spelled). Re-running the same operation with different quoting or a different tool "
        "will not change the answer — if you believe this is a false positive, stop and "
        "report it in your AGENT_OUTPUT envelope with block_reason.\n"
    )
    sys.stderr.write(full_msg)
    sys.exit(2)


def _write_claude_spawn_block_event(
    command: str,
    reason: str,
    cwd: str,
    worktree_id: str | None,
) -> None:
    """Write a structured block event for a claude_spawn_forbidden denial.

    Fields: block_reason, command, matched_pattern, cwd, worktree_id, timestamp.
    Written to the same daily blocks-*.jsonl file as regular telemetry so the
    dashboard can surface it within one loop iteration (D#439 AC3).

    Never raises — event write failure must not affect the hook decision.
    """
    try:
        import datetime

        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"

        # Extract matched_pattern from reason string "claude_spawn_forbidden: matched pattern 'X'"
        matched_pattern = ""
        if "matched pattern" in reason:
            try:
                matched_pattern = reason.split("matched pattern")[-1].strip().strip("'\"")
            except Exception:
                matched_pattern = reason

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "decision": "block",
            "block_reason": "claude_spawn_forbidden",
            "reason": reason,
            "command": _clean(command, 500),
            "matched_pattern": matched_pattern,
            "cwd": cwd,
            "worktree_id": worktree_id,
        }
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(_telemetry_line(entry))
    except Exception:
        pass  # Swallow all telemetry errors


def _write_agent_spawn_block_event(
    cwd: str,
    worktree_id: str | None,
    reason: str,
    args: dict,
) -> None:
    """Write a structured audit row for a blocked Agent() spawn attempt.

    kind: "sandbox_block_agent_spawn" — cwd + attempted target task/prompt.
    Never raises.
    """
    try:
        import datetime

        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Agent",
            "kind": "sandbox_block_agent_spawn",
            "decision": "block",
            "reason": reason,
            "cwd": cwd,
            "worktree_id": worktree_id,
            "attempted_target": _clean(args.get("prompt", args.get("task_prompt", "")), 300),
        }
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(_telemetry_line(entry))
    except Exception:
        pass


def _write_gh_api_mutation_block_event(
    cwd: str,
    worktree_id: str | None,
    command: str,
) -> None:
    """Write a structured audit row for a blocked gh api mutation attempt.

    kind: "sandbox_block_gh_api_mutation" — cwd + attempted call (truncated).
    Never raises.
    """
    try:
        import datetime

        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "kind": "sandbox_block_gh_api_mutation",
            "decision": "block",
            "cwd": cwd,
            "worktree_id": worktree_id,
            "attempted_call": _clean(command, 500),
        }
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(_telemetry_line(entry))
    except Exception:
        pass


def _resolve_role(worktree_id: str | None) -> tuple[str | None, str | None]:
    """Resolve the acting role for an audit row, honestly (D#2550).

    Returns (role, role_source). `role` is either a real role name or None —
    never an opaque worktree id wearing a "role" label. `role_source` is set
    whenever `role` is None, naming why resolution did not happen.

    There is no live join available to this hook today. The one honest
    binding — the spawner recording which role owns a given worktree
    directory name, so it could be looked up here — is not written anywhere
    in the tree; establishing it means touching the spawner
    (scripts/spawn-agent.sh), which is out of scope for this fix. `WORKTREE_ID`
    is deliberately not read as a substitute: it is an env var the acting
    shell exports, so it is self-asserted — that was the original defect, not
    a fix for it. Nothing in the live spawn pipeline sets it either way.

    A resolution failure here must degrade to `role: null`, never to a block —
    this function only feeds a log line, and over-blocking on a log field
    would be strictly worse than the mislabel it replaces.
    """
    return None, "no_spawner_binding: worktree_id -> agent_run.role join not established (D#2550)"


def _write_gh_api_mutation_allow_event(
    cwd: str,
    worktree_id: str | None,
    mutation_names: list[str],
) -> None:
    """Write a structured audit row when an allowlisted GraphQL mutation is permitted.

    kind: "sandbox_allow_graphql_mutation" — cwd + mutation_names + worktree_id + role.
    Written to both the daily hook-events file and <state_dir>/audit.jsonl.
    Never raises.

    `role` is a log field, never a decision input (D#2550) — nothing here or
    downstream enforces on it. It used to alias the acting agent's opaque
    worktree id (e.g. "agent-<hex>") as though it were a role, which named no
    role at all. `worktree_id` now carries that value honestly under its own
    name, and `role` is either a real role name (from a future resolvable
    binding) or `null` with a `role_source` explaining why — see
    _resolve_role() above.
    """
    try:
        import datetime

        role, role_source = _resolve_role(worktree_id)

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "kind": "sandbox_allow_graphql_mutation",
            "decision": "allow",
            "cwd": cwd,
            "mutation_names": mutation_names,
            "worktree_id": worktree_id,
            "role": role,
        }
        if role is None:
            entry["role_source"] = role_source
        line = _telemetry_line(entry)

        # Write to daily hook-events file (consistent with other sandbox events)
        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(line)

        # Also write to state-dir audit.jsonl for cross-subsystem observability.
        # D#2447: the old fallback (Path's home-dir lookup) falls through to
        # a passwd-database lookup when HOME is unset, silently rerouting a
        # hand-driven run (HOME deliberately unset to test the unset path)
        # to the operator's real production state dir. Read HOME explicitly
        # and decline the append entirely when neither override is set — a
        # genuine run always has HOME set, so this is byte-identical on the
        # production path.
        _state_dir_override = os.environ.get("AUTONOMOUS_TEAM_STATE_DIR")
        _home = os.environ.get("HOME")
        if _state_dir_override:
            state_dir = default_state_dir(_home or "", _state_dir_override)
        elif _home:
            state_dir = default_state_dir(_home)
        else:
            state_dir = None
        if state_dir is not None and state_dir.exists():
            audit_log = state_dir / "audit.jsonl"
            with open(audit_log, "a") as fh:
                fh.write(line)
    except Exception:
        pass


def _write_foreign_defer_event(
    cwd: str,
    tool: str,
    worktree_id: str | None,
) -> None:
    """Audit row when the af sandbox DEFERS to a foreign self-governed team.

    kind: "sandbox_foreign_self_governed_defer" — the af hook fires inside a
    sibling team's session (e.g. lafk-demo) and allows the call so that team's
    own session can spawn/mutate. Written to the daily hook-events file only
    (a foreign cwd has no af state-dir relevance). Never raises.
    """
    try:
        import datetime

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": tool,
            "kind": "sandbox_foreign_self_governed_defer",
            "decision": "allow",
            "cwd": cwd,
            "worktree_id": worktree_id,
        }
        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(_telemetry_line(entry))
    except Exception:
        pass


def _write_archive_protocol_warning_event(
    cwd: str,
    command: str,
) -> None:
    """Write a structured warning audit row when the Team Lead issues a git rm.

    kind: "archive_protocol_warning" — records the violation in the daily
    hook-events file and in <state_dir>/audit.jsonl so the drift scanner and
    dashboard can surface it.  The command is still ALLOWED (exit 0); this
    write is purely for observability / discipline enforcement.

    Fields: ts, tool, kind, decision, cwd, tier, command (truncated to 500).
    Never raises — telemetry failure must not block the tool call.
    """
    try:
        import datetime

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "kind": "archive_protocol_warning",
            "decision": "warn",
            "tier": "team_lead",
            "cwd": cwd,
            "command": _clean(command, 500),
        }
        line = _telemetry_line(entry)

        # Write to daily hook-events file
        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(line)

        # Also write to state-dir audit.jsonl for cross-subsystem observability.
        # D#2447: same passwd-fallback fix as the write site above — read HOME
        # explicitly and decline the append when neither override is set,
        # instead of falling through the old home-dir lookup to the operator's
        # real production state dir.
        _state_dir_override = os.environ.get("AUTONOMOUS_TEAM_STATE_DIR")
        _home = os.environ.get("HOME")
        if _state_dir_override:
            state_dir = default_state_dir(_home or "", _state_dir_override)
        elif _home:
            state_dir = default_state_dir(_home)
        else:
            state_dir = None
        if state_dir is not None and state_dir.exists():
            audit_log = state_dir / "audit.jsonl"
            with open(audit_log, "a") as fh:
                fh.write(line)
    except Exception:
        pass  # Swallow all telemetry errors


def _write_head_flip_warning_event(
    cwd: str,
    command: str,
) -> None:
    """Write a structured warning audit row when the Team Lead issues a git
    command that moves HEAD or the `main` ref (D#2324).

    kind: "head_flip_warning" — records the invocation in the daily
    hook-events file and in <state_dir>/audit.jsonl, mirroring
    _write_archive_protocol_warning_event above field for field.

    This OBSERVES. It does not prevent. The command is still ALLOWED (exit 0)
    and no verb becomes newly unavailable at this tier — the whole point is
    that a HEAD flip in the operator checkout stops depending on an agent
    volunteering it afterwards. The incident behind D#2324 was corrected by a
    `git reset --hard`, so blocking here would have stopped the repair.

    Fields: ts, tool, kind, decision, cwd, tier, command (truncated to 500).
    Never raises — telemetry failure must not block the tool call.
    """
    try:
        import datetime

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "kind": "head_flip_warning",
            "decision": "warn",
            "tier": "team_lead",
            "cwd": cwd,
            "command": _clean(command, 500),
        }
        line = _telemetry_line(entry)

        # Write to daily hook-events file
        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(line)

        # Also write to state-dir audit.jsonl for cross-subsystem observability.
        # D#2447: same passwd-fallback fix as the write site above — read HOME
        # explicitly and decline the append when neither override is set,
        # instead of falling through the old home-dir lookup to the operator's
        # real production state dir.
        _state_dir_override = os.environ.get("AUTONOMOUS_TEAM_STATE_DIR")
        _home = os.environ.get("HOME")
        if _state_dir_override:
            state_dir = default_state_dir(_home or "", _state_dir_override)
        elif _home:
            state_dir = default_state_dir(_home)
        else:
            state_dir = None
        if state_dir is not None and state_dir.exists():
            audit_log = state_dir / "audit.jsonl"
            with open(audit_log, "a") as fh:
                fh.write(line)
    except Exception:
        pass  # Swallow all telemetry errors


def _write_unclassified_command_event(cwd: str, command: str) -> None:
    """Record a Bash command that classify_bash declined to vet (D#2448).

    kind: "unclassified_oversize_command" — same warn+audit shape as
    _write_head_flip_warning_event above, and for the same reason: the command
    is ALLOWED, and the point of the row is that the allow stops being silent.

    A quoted region past the classifier's ceiling costs O(L**2) in CPython's
    shlex, so classify_bash does not tokenise it. That means this command was
    NOT vetted — this row is the only trace that a Bash call went through
    unexamined. It OBSERVES; it does not prevent. Blocking instead would turn
    "I could not afford to look" into "denied", which is the over-blocking
    CLAUDE.md names as the worse failure for this file.

    Never raises — telemetry failure must not block the tool call.
    """
    try:
        import datetime

        entry = {
            "ts": datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z"),
            "tool": "Bash",
            "kind": "unclassified_oversize_command",
            "decision": "warn",
            "cwd": cwd,
            "command_bytes": len(command),
            "command": _clean(command, 500),
        }
        line = _telemetry_line(entry)

        _TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
        log_file = _TELEMETRY_DIR / f"blocks-{date.today().isoformat()}.jsonl"
        with open(log_file, "a", opener=_owner_only) as fh:
            fh.write(line)

        # Also write to state-dir audit.jsonl for cross-subsystem observability.
        # D#2447: same passwd-fallback fix as the write site above — read HOME
        # explicitly and decline the append when neither override is set,
        # instead of falling through the old home-dir lookup to the operator's
        # real production state dir.
        _state_dir_override = os.environ.get("AUTONOMOUS_TEAM_STATE_DIR")
        _home = os.environ.get("HOME")
        if _state_dir_override:
            state_dir = default_state_dir(_home or "", _state_dir_override)
        elif _home:
            state_dir = default_state_dir(_home)
        else:
            state_dir = None
        if state_dir is not None and state_dir.exists():
            audit_log = state_dir / "audit.jsonl"
            with open(audit_log, "a") as fh:
                fh.write(line)
    except Exception:
        pass  # Swallow all telemetry errors


def main() -> None:
    # 1. Parse stdin
    try:
        raw = sys.stdin.read()
        payload = json.loads(raw)
    except Exception as exc:
        # If we can't parse the input, allow (fail open) but log the parse error.
        sys.stderr.write(f"[sandbox] WARNING: could not parse hook input: {exc}\n")
        sys.exit(0)

    # 1a. Valid JSON, wrong shape (D#2448 item 10). `json.loads` is happy with a
    #     list, a string or a number at the top level, and every accessor below
    #     assumes a dict — `payload.get("tool_name")` raised AttributeError on
    #     those, printed a full traceback, and then exited 0 anyway.
    #
    #     Failing open is correct and does not change here: this hook must never
    #     be the reason a tool call dies. The traceback was the defect. It reads
    #     like a real error in an agent's tool output, and the lesson an agent
    #     takes from a traceback that turns out not to matter is to stop reading
    #     hook output — which costs us the messages that DO matter. Same exit
    #     status, one quiet line instead.
    if not isinstance(payload, dict):
        sys.stderr.write(
            "[sandbox] WARNING: hook input was valid JSON but not an object "
            f"(got {type(payload).__name__}) — allowing without checks\n"
        )
        sys.exit(0)

    # 1b. Record the payload's shape once per distinct key set (D#2324). This
    #     sits above every tier branch on purpose: the question it exists to
    #     answer is what Claude Code hands this hook, which is the same
    #     question whether the call is about to be allowed, blocked, or
    #     deferred to a sibling team. See hooks/payload_shape.py — it observes,
    #     it cannot raise, and its return value is deliberately ignored because
    #     nothing it finds should change what happens next.
    record_payload_shape(payload, _TELEMETRY_DIR)

    tool_name: str = payload.get("tool_name", "")
    tool_input: dict = payload.get("tool_input", {})
    cwd: str = payload.get("cwd", os.getcwd())
    # What the log records: never text made from tool_input, see log_redaction.
    logged = tool_input.get("command", "") if tool_name == "Bash" and isinstance(tool_input, dict) else tool_input

    # 2. Determine context tier from CWD
    cwd_tier = classify_cwd(cwd)
    worktree_id = is_worktree(cwd)

    # 2b. Foreign self-governed team defer. This hook is registered globally
    #     (~/.claude) so it also fires inside sibling autonomous-team sessions
    #     (e.g. learningappforkids at <home>/lafk-demo). Those teams govern
    #     themselves; without this defer their cwd classifies as "untrusted" and
    #     every spawn/mutation in their OWN session is blocked. Allow + audit so
    #     the sibling team's session can operate. Worktrees and our own repo are
    #     excluded inside is_foreign_self_governed, so this cannot relax af's own
    #     sub-agent sandbox. See feedback_global_sandbox_multi_team_defer.
    if is_foreign_self_governed(cwd):
        _write_foreign_defer_event(cwd, tool_name, worktree_id)
        _allow(tool_name, cwd, logged, worktree_id)
        return

    # 3. Team Lead exemption: if tier is "team_lead", allow everything — but first
    #    check for `git rm` Bash calls and emit an archive_protocol_warning audit row
    #    + stderr warning so violations are observable even though they are not blocked.
    #    The Team Lead needs full git access (merges, branch ops, etc.), so we NEVER
    #    hard-block this tier — warn+audit is the enforcement mechanism here.
    #
    #    D#2324 adds a second warn+audit check of the same shape, for the git
    #    verbs that move HEAD or the `main` ref. It observes only: exit stays 0
    #    and no command that runs at this tier today stops running. The two
    #    checks are independent — a command can be both, and then writes both
    #    rows.
    if cwd_tier == "team_lead":
        if tool_name == "Bash":
            command = tool_input.get("command", "")
            if is_real_git_rm_invocation(command, exempt_cached=True):
                _write_archive_protocol_warning_event(cwd=cwd, command=command)
                sys.stderr.write(
                    "[sandbox] WARNING: git rm in main repo violates archive protocol"
                    " — use git mv to archive/<name>-<date>/ instead. "
                    "See CLAUDE.md Archive Protocol.\n"
                )
            if is_head_flipping_git_invocation(command):
                _write_head_flip_warning_event(cwd=cwd, command=command)
                sys.stderr.write(
                    "[sandbox] WARNING: this command moves HEAD or the main ref in the"
                    " main repo — recorded as head_flip_warning, NOT blocked. If it was"
                    " meant for a worktree, address it with git -C <path> so a wrong"
                    " path fails loudly instead of landing here.\n"
                )
        _allow(tool_name, cwd, logged, worktree_id)
        return  # unreachable after sys.exit, but keeps type-checker happy

    # 3b. Agent() tool — block from any non-team-lead context.
    if tool_name == "Agent":
        agent_decision = classify_agent_spawn(cwd, tool_input)
        if not agent_decision.allow:
            _write_agent_spawn_block_event(
                cwd=cwd,
                worktree_id=worktree_id,
                reason=agent_decision.reason,
                args=tool_input,
            )
            _block(tool_name, cwd, _clean(tool_input, 300), worktree_id, agent_decision.reason)
        else:
            _allow(tool_name, cwd, logged, worktree_id)
        return

    # 4. For non-team-lead tiers (worktree or untrusted), route by tool type.
    if tool_name == "Bash":
        command = tool_input.get("command", "")

        # 4-0. Cost ceiling (D#2448). This sits ahead of EVERY check below, not
        #      just classify_bash, because all three tokenise the command and a
        #      quoted region past the ceiling costs O(L**2) in CPython's shlex
        #      in each of them independently. Measured on a 1.2 MB command:
        #      classify_background 11.9 s + check_claude_spawn 12.7 s +
        #      classify_bash 0.06 s. Gating only classify_bash left 24.6 s of
        #      the 26.5 s total in place — the ceiling has to be the hook's
        #      decision, not one classifier's.
        #
        #      ALLOW and record, never block: refusing to classify means not
        #      knowing whether the command was safe, and turning "I could not
        #      afford to look" into "denied" is the over-blocking CLAUDE.md
        #      names as the worse failure for this file.
        if has_unvettable_span(command):
            _write_unclassified_command_event(cwd=cwd, command=command)
            _allow(tool_name, cwd, logged, worktree_id)
            return  # unreachable — _allow exits

        bg_decision = classify_background(tool_input)  # D#2070
        if not bg_decision.allow:
            _block(tool_name, cwd, command, worktree_id, bg_decision.reason)

        # 4a. claude-spawn deny-list check (D#439) — runs before classify_bash.
        spawn_decision = check_claude_spawn([], command)
        if not spawn_decision.allow:
            _write_claude_spawn_block_event(
                command=command,
                reason=spawn_decision.reason,
                cwd=cwd,
                worktree_id=worktree_id,
            )
            _block(tool_name, cwd, command, worktree_id, spawn_decision.reason)
            return  # unreachable

        decision = classify_bash(command, cwd)
        if not decision.allow:
            # Emit dedicated audit row for gh api mutation blocks.
            if "sandbox_block_gh_api_mutation" in decision.reason:
                _write_gh_api_mutation_block_event(cwd=cwd, worktree_id=worktree_id, command=command)
            _block(tool_name, cwd, command, worktree_id, decision.reason)
        else:
            # If this is an allowlisted GraphQL mutation, emit an audit allow row.
            if _GH_API_GRAPHQL_MUTATION.search(command):
                names = _extract_graphql_mutation_names(command)
                if names:
                    _write_gh_api_mutation_allow_event(
                        cwd=cwd, worktree_id=worktree_id, mutation_names=names
                    )
            _allow(tool_name, cwd, command, worktree_id)

    elif tool_name in ("Edit", "Write", "NotebookEdit"):
        # NotebookEdit writes a file too; it only names it differently.
        path_key = "notebook_path" if tool_name == "NotebookEdit" else "file_path"
        # For untrusted CWD, block all Edit/Write (classify_path_write only checks
        # worktree-relative paths; untrusted paths have no worktree root to compare).
        if cwd_tier == "untrusted":
            _block(tool_name, cwd, tool_input.get(path_key, ""), worktree_id,
                   "untrusted cwd: all mutations are blocked outside repo and worktree paths")
            return
        file_path = tool_input.get(path_key, "")
        decision = classify_path_write(file_path, cwd)
        if not decision.allow:
            _block(tool_name, cwd, file_path, worktree_id, decision.reason)
        else:
            _allow(tool_name, cwd, file_path, worktree_id)

    elif tool_name == "EnterWorktree":
        # D#2050: refuse at the call site when a worktree-pinned sub-agent
        # targets a DIFFERENT worktree — see hooks/enter_worktree_rule.py for
        # why (EnterWorktree succeeding there is a one-way trip; ExitWorktree
        # itself refuses to undo it for a sub-agent caller). Every other
        # shape — same worktree, non-worktree caller, or a tool_input shape
        # this rule doesn't recognise — is allowed, per that module's own
        # fail-open policy.
        decision = classify_enter_worktree(cwd, tool_input)
        if not decision.allow:
            _block(tool_name, cwd, _clean(tool_input, 300), worktree_id, decision.reason)
        else:
            if decision.reason.startswith("unrecognised_enter_worktree_shape"):
                # Acceptance item 4: name the unrecognised shape rather than
                # guess at it. Reuses payload_shape.py's writer (D#2324) on
                # tool_input itself, so the observation row's key set is the
                # EnterWorktree payload's own keys, not the outer envelope's
                # (cwd/tool_name/tool_input) that main() already records above.
                record_payload_shape(tool_input, _TELEMETRY_DIR)
            _allow(tool_name, cwd, logged, worktree_id)

    else:
        # Unknown tool — allow (hook is registered only for
        # Bash/Edit/Write/NotebookEdit/Agent/EnterWorktree)
        _allow(tool_name, cwd, logged, worktree_id)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception:
        # Unexpected error — fail open, log to stderr
        sys.stderr.write(f"[sandbox] INTERNAL ERROR:\n{traceback.format_exc()}\n")
        sys.exit(0)
