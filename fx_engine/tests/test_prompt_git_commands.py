"""Every git command a built spawn prompt tells an agent to run must get past
the sandbox hook for a sub-agent in its worktree.

A prompt that names a command the hook refuses stops an agent before it has
done anything: it is told to check its worktree and is blocked for doing it.
Each command is tried as written and with stderr redirected away, which agents
add on their own and which makes the hook refuse some read-only spellings.
Nothing is run: the hook's rules are pure functions.
"""
import re
from pathlib import Path

import pytest

from fx_engine import prompt_builder
from hooks import sandbox_rules

WORKTREE = "/home/x/project/.claude/worktrees/agent-abc123"
ROLES = sorted(p.stem for p in (Path(prompt_builder.__file__).parent / "spawn_templates").glob("*.tmpl"))
UNPROVISIONED = ("", "agent_tool_provisions", "pr_resolution_failed", "pr_amend")

# Named in a prompt as something never to do.
NEVER = {"git rm", "git add ."}

_SPAN = re.compile(r"`(git [^`\n]+)`")
_LINE = re.compile(r"^\s*(?:[A-Z_]+=\"?\$\(|\( cd [^;]+; )?(git [^\n]+)", re.MULTILINE)
_SUBSTITUTION = re.compile(r"\$\((git [^()]+)\)")


def git_commands(text):
    found = set()
    for pattern in (_SPAN, _LINE, _SUBSTITUTION):
        for command in pattern.findall(text):
            command = command.split("`")[0].split(" # ")[0].rstrip(" \\&;")
            if pattern is not _SPAN:
                # Drop what closes a substitution or a group that was opened before `git`.
                while command.endswith(")") and command.count(")") > command.count("("):
                    command = command[:-1].rstrip(' "')
            found.add(command)
    return found


def refused(command):
    command = re.sub(r"<[^<>\n]*>|\{\{?[^{}\n]*\}\}?", "x", command)
    for form in (command, command + " 2>/dev/null"):
        decision = sandbox_rules.classify_bash(form, WORKTREE)
        if not decision.allow:
            return f"{form!r}: {decision.reason}"
    return ""


def prompts(role):
    for variant in (None, *UNPROVISIONED):
        for host in ("static-only", "host"):
            yield prompt_builder.SpawnPrompt(
                role=role,
                discussion=1,
                pr=2,
                pr_branch="engine/example",
                pr_repo="acme/code",
                pr_host_execution=host,
                task_prompt="work",
                hook_event_id=f"{role}-1",
                worktree_path=WORKTREE if variant is None else None,
                worktree_unprovisioned=variant is not None,
                worktree_unprovisioned_reason=variant or "",
            ).render()


def test_the_extraction_finds_the_commands():
    text = "run `git log -1`, then:\n  git fetch -q origin\n  X=$(git rev-parse HEAD)\n"
    assert git_commands(text) == {"git log -1", "git fetch -q origin", "git rev-parse HEAD"}


@pytest.mark.parametrize("role", ROLES)
def test_the_built_prompt_names_no_refused_git_command(role):
    commands = set().union(*(git_commands(p) for p in prompts(role)))
    bad = sorted(filter(None, (refused(c) for c in commands - NEVER)))
    assert not bad, "\n".join(bad)
