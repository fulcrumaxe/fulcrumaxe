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

CARDS = sorted((Path(prompt_builder.__file__).parents[1] / ".claude" / "agents").glob("*.md"))

# Named without arguments to talk about it, never something to type.
NAMED_ONLY = {"git rm"}

_SPAN = re.compile(r"`(git [^`\n]+)`")
# "Never use `git rm`", "not `git worktree add`", "`git branch` is blocked": not instructions.
# Only the clause the span stands in is read, so "Never X — use `Y`" still checks Y.
_CLAUSE_END = re.compile(r"[.!?;:—–]\*{0,2}\s|\n\s*\n|\n\s*(?:[-*#] |\d+\. )|`")
_FORBIDS_BEFORE = re.compile(r"\b(never|not|no|don't|cannot)\b", re.IGNORECASE)
_FORBIDS_AFTER = re.compile(r"^\s*(is|are)\s+(always[ -])?(never|blocked|refused|forbidden)", re.IGNORECASE)
_LINE = re.compile(r"^\s*(?:[A-Z_]+=\"?\$\(|\( cd [^;]+; )?(git [^\n]+)", re.MULTILINE)
_SUBSTITUTION = re.compile(r"\$\((git [^()]+)\)")


def forbidden(text, match):
    """True when the sentence around a quoted command says not to run it."""
    before = _CLAUSE_END.split(text[: match.start()])[-1]
    return bool(_FORBIDS_BEFORE.search(before) or _FORBIDS_AFTER.search(text[match.end():]))


def git_commands(text):
    """The git commands `text` tells an agent to run. A line of code is always one."""
    found = set()
    for pattern in (_SPAN, _LINE, _SUBSTITUTION):
        for match in pattern.finditer(text):
            if pattern is _SPAN and forbidden(text, match):
                continue
            command = match.group(1).split("`")[0].split(" # ")[0].rstrip(" \\&;")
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


TEMPLATES = Path(prompt_builder.__file__).parent / "spawn_templates"


def template(name):
    return (TEMPLATES / f"{name}.tmpl").read_text(encoding="utf-8")


@pytest.mark.parametrize("role", ["code-reviewer", "security-reviewer"])
def test_a_reviewer_sets_its_pass_label_on_the_head_it_reviewed(role):
    text = template(role)
    label = role.removesuffix("er") + "-passed"  # code-review-passed
    assert "--add-label " + label not in text
    assert f'refresh-gate-label.sh" {{pr_number}} {label} <sha> "{{{{pr_repo}}}}"' in text


def test_the_gate_runner_comes_from_the_filled_in_folder():
    text = template("code-reviewer")
    assert "OP_ROOT=$(dirname" not in text
    assert 'OP_ROOT="__PR_OPERATOR_ROOT__"\n     if [ -x "$OP_ROOT/scripts/gate1-invoke.sh" ]' in text


# A title or a branch name is its author's text: in a command line, a `$( )` in it runs.
@pytest.mark.parametrize("path", sorted(TEMPLATES.glob("*.tmpl")), ids=lambda p: p.stem)
def test_no_title_or_branch_name_is_written_into_a_command(path):
    bad = [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if re.search(r"\b(git (commit|push|checkout|fetch)|gh (pr|issue|api))\b.*\{\{(discussion_title|pr_title|pr_branch)\}\}", line)
        or re.search(r"HEAD:refs/heads/\{\{pr_branch\}\}[\"']", line)
    ]
    assert not bad, "\n".join(bad)


ROOT = Path(prompt_builder.__file__).parents[1]
ALL_CARDS = sorted([*CARDS, *(ROOT / "agents").glob("*.md")])


@pytest.mark.parametrize("path", ALL_CARDS, ids=lambda p: str(p.relative_to(ROOT)))
def test_no_role_card_writes_a_title_or_branch_name_into_a_command(path):
    bad = [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if re.search(r"(\b(git (commit|push|checkout|fetch)|gh (pr|issue|api))\b|HEAD:refs/heads/).*"
                     r"\{\{?(title|discussion_title|pr_title|pr_branch)\}\}?", line)
    ]
    assert not bad, "\n".join(bad)


@pytest.mark.parametrize("path", [TEMPLATES / "docs-writer.tmpl", ROOT / "agents" / "docs-writer.md",
                                  ROOT / ".claude" / "agents" / "docs-writer.md"],
                         ids=lambda p: str(p.relative_to(ROOT)))
def test_a_pr_from_a_fork_is_not_pushed_to(path):
    # A fork's branch name (say `main`) names one of our own branches here.
    text = path.read_text(encoding="utf-8")
    reads = [line for line in text.splitlines() if "PR_BRANCH=\"$(" in line and "gh pr view" in line]
    assert reads and all("isCrossRepository == false" in line for line in reads)
    assert "HEAD:refs/heads/${PR_BRANCH:?" in text


@pytest.mark.parametrize("role", ["code-reviewer", "security-reviewer", "acceptance-tester"])
def test_a_role_whose_verdict_sets_a_pass_label_is_asked_for_the_head(role):
    for path in (TEMPLATES / f"{role}.tmpl", ROOT / "agents" / f"{role}.md", ROOT / ".claude" / "agents" / f"{role}.md"):
        assert '"head_sha"' in path.read_text(encoding="utf-8"), path


@pytest.mark.parametrize("path", [TEMPLATES / "docs-writer.tmpl", ROOT / "agents" / "docs-writer.md",
                                  ROOT / ".claude" / "agents" / "docs-writer.md"],
                         ids=lambda p: str(p.relative_to(ROOT)))
def test_the_docs_writer_runs_nothing_from_the_pr_tree(path):
    # A script sourced after `cd "$DEST"`, or a git hook there, would be the PR's own.
    text = path.read_text(encoding="utf-8")
    assert 'cd "$DEST"' not in text
    assert not re.search(r"inside `?\$DEST", text)
    # Once the PR's tree exists, no helper is named by a path the current folder decides.
    after = text[text.index("pr_tree_provision {"):].split("AGENT_OUTPUT")[0].split("## Docs-Coverage Gate")[0]
    for command in after.replace("\\\n", " ").splitlines():
        if re.search(r"\b(source|bash) scripts/", command):
            assert 'cd "${OP_ROOT:?}"' in command, command
    pushes = [line for line in text.splitlines() if re.search(r'git -C "\$DEST" .*\b(commit|push)\b', line)]
    assert len(pushes) == 2 and all("-c core.hooksPath=/dev/null " in line for line in pushes)


def test_the_extraction_finds_the_commands():
    text = "run `git log -1`, then:\n  git fetch -q origin\n  X=$(git rev-parse HEAD)\n"
    assert git_commands(text) == {"git log -1", "git fetch -q origin", "git rev-parse HEAD"}


def test_a_line_that_says_never_is_not_an_instruction():
    text = (
        "Never use `git rm` — use `git mv a b` instead.\n"
        "Build it with the helper, not `git worktree add`.\n"
        "`git checkout` is always blocked.\n"
        "# Right — the reset never happens\n  git reset --hard X\n"
    )
    assert git_commands(text) == {"git mv a b", "git reset --hard X"}


@pytest.mark.parametrize("role", ROLES)
def test_the_built_prompt_names_no_refused_git_command(role):
    commands = set().union(*(git_commands(p) for p in prompts(role)))
    bad = sorted(filter(None, (refused(c) for c in commands - NAMED_ONLY)))
    assert not bad, "\n".join(bad)


@pytest.mark.parametrize("card", CARDS, ids=lambda p: p.stem)
def test_the_role_card_names_no_refused_git_command(card):
    commands = git_commands(card.read_text(encoding="utf-8"))
    bad = sorted(filter(None, (refused(c) for c in commands - NAMED_ONLY)))
    assert not bad, "\n".join(bad)
