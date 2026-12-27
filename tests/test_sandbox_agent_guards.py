"""Two guards for sub-agents, tried through hooks/sandbox.py itself.

A sub-agent does not change a Discussion itself (it writes to its outbox), and
the worktree guard resolves a path before judging it, so a relative spelling or a
link is treated like the absolute path it lands on.

Each case runs the real hook on a throwaway project. The project is made inside
this checkout, not under /tmp: the guard allows every write under /tmp, so a
project there would pass without measuring anything.

Run with:
    AUTONOMOUS_TEAM_STATE_DIR="$(mktemp -d)" python3 -m pytest tests/test_sandbox_agent_guards.py -q
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parent.parent
_HOOK = _REPO / "hooks" / "sandbox.py"

_QUERY = "gh api graphql -f query='mutation {{ {name}(input:{{{args}}}) {{ clientMutationId }} }}'"


@pytest.fixture(scope="module")
def project():
    base = Path(tempfile.mkdtemp(prefix=".guard-project-", dir=_REPO))
    main = base / "project"
    wt = main / ".claude" / "worktrees" / "agent-a1"
    for folder in (
        main / ".git",
        main / ".autonomous-team",
        main / "scripts",
        main / "node_modules" / "pkg",
        wt / "scripts",
        wt / "src" / "deep",
        base / "home",
        base / "state",
    ):
        folder.mkdir(parents=True)
    (main / ".autonomous-team" / "config.json").write_text("{}\n")
    (main / "scripts" / "shared.sh").write_text("echo shared\n")
    (wt / "out-link").symlink_to(main / ".autonomous-team")
    (wt / "node_modules").symlink_to(main / "node_modules")
    yield main, wt, base
    shutil.rmtree(base, ignore_errors=True)


def _hook(project, tool: str, tool_input: dict, cwd: Path) -> tuple[int, str]:
    main, _wt, base = project
    env = dict(os.environ)
    env.update(
        SANDBOX_MAIN_REPO_ROOT=str(main),
        AUTONOMOUS_TEAM_STATE_DIR=str(base / "state"),
        HOME=str(base / "home"),
    )
    done = subprocess.run(
        [sys.executable, str(_HOOK)],
        input=json.dumps({"tool_name": tool, "tool_input": tool_input, "cwd": str(cwd)}),
        capture_output=True,
        text=True,
        env=env,
        timeout=60,
        check=False,
    )
    return done.returncode, done.stderr


def _bash(project, command: str, cwd: Path | None = None) -> tuple[int, str]:
    return _hook(project, "Bash", {"command": command}, cwd or project[1])


# --- A. Discussion changes ---------------------------------------------------

_DISCUSSION_CHANGES = [
    ("createDiscussion", 'title:"t"'),
    ("updateDiscussion", 'discussionId:"x",body:"b"'),
    ("closeDiscussion", 'discussionId:"x"'),
    ("addDiscussionComment", 'discussionId:"x",body:"b"'),
    ("updateDiscussionComment", 'commentId:"x",body:"b"'),
    ("addLabelsToLabelable", 'labelableId:"D_kwDOabc123",labelIds:["l"]'),
    ("removeLabelsFromLabelable", 'labelableId:"D_kwDOabc123",labelIds:["l"]'),
]


@pytest.mark.parametrize("name,args", _DISCUSSION_CHANGES, ids=[n for n, _ in _DISCUSSION_CHANGES])
def test_agent_discussion_change_is_refused_and_names_the_outbox(project, name, args):
    code, err = _bash(project, _QUERY.format(name=name, args=args))
    assert code == 2, err
    assert ".discussion-outbox/" in err


def test_discussion_label_with_the_id_passed_as_a_field(project):
    command = (
        "gh api graphql -f query='mutation($id:ID!) "
        '{ addLabelsToLabelable(input:{labelableId:$id,labelIds:["l"]}) { clientMutationId } }\' '
        "-f id=D_kwDOabc123"
    )
    assert _bash(project, command)[0] == 2


@pytest.mark.parametrize(
    "command",
    [
        _QUERY.format(name="addLabelsToLabelable", args='labelableId:"PR_kwDOabc123",labelIds:["l"]'),
        "gh api graphql -f query='query { repository(owner:\"o\",name:\"n\") { discussion(number:1) { body } } }'",
        "source scripts/lib/gh-label.sh && apply_label 5 code-review-passed",
        "mkdir -p .discussion-outbox && echo text > .discussion-outbox/comment.md",
    ],
    ids=["pr-label", "discussion-read", "label-helper", "outbox"],
)
def test_agent_keeps_reading_labelling_prs_and_using_the_outbox(project, command):
    code, err = _bash(project, command)
    assert code == 0, err


def test_team_lead_still_publishes(project):
    main = project[0]
    for command in (
        _QUERY.format(name="updateDiscussion", args='discussionId:"x",body:"b"'),
        "python3 scripts/publish-discussions.py ready 5",
        "bash scripts/merge-and-hook.sh --pr 5",
    ):
        code, err = _bash(project, command, cwd=main)
        assert code == 0, f"{command}: {err}"


# --- B. Relative paths -------------------------------------------------------

_OUT = "../../.."

_REFUSED_COMMANDS = [
    f"echo '{{}}' > {_OUT}/.autonomous-team/config.json",
    f"echo x >> {_OUT}/.autonomous-team/config.json",
    f"echo x | tee {_OUT}/.autonomous-team/config.json",
    f"cp src/new.json {_OUT}/.autonomous-team/config.json",
    f"cp -t {_OUT}/scripts src/new.sh",
    f"mv {_OUT}/scripts/shared.sh src/shared.sh",
    f"sed -i s/a/b/ {_OUT}/.autonomous-team/config.json",
    f"rm {_OUT}/.autonomous-team/config.json",
    f"touch {_OUT}/scripts/new.sh",
    f"cd src && echo x > ../{_OUT}/.autonomous-team/config.json",
    "echo x > out-link/config.json",
    "rm out-link/config.json",
    f"python3 -c \"open('{_OUT}/.autonomous-team/config.json','w').write('x')\"",
    f"bash -c 'echo x > {_OUT}/.autonomous-team/config.json'",
    f"python3 {_OUT}/scripts/publish-discussions.py ready 5",
    f"cd {_OUT} && python3 scripts/publish-discussions.py ready 5",
    "python3 scripts/publish-discussions.py ready 5",
    "python3 -I scripts/publish-discussions.py post 5 .discussion-outbox/comment.md",
    "python3 scripts/publish-discussions.py publish .discussion-outbox/new/x",
    f"bash {_OUT}/scripts/merge-and-hook.sh --pr 5",
    "bash scripts/merge-and-hook.sh --pr 5",
    "./scripts/merge-and-hook.sh --pr 5",
    "cd src\ntimeout 60 bash ../scripts/merge-and-hook.sh --pr 5",
    "bash scripts/set-ci-kill-switch.sh on",
]


@pytest.mark.parametrize("command", _REFUSED_COMMANDS)
def test_relative_way_out_of_the_worktree_is_refused(project, command):
    code, err = _bash(project, command)
    assert code == 2, err


@pytest.mark.parametrize(
    "path",
    [f"{_OUT}/.autonomous-team/config.json", "out-link/config.json"],
    ids=["dotdot", "link"],
)
def test_file_tool_path_is_resolved(project, path):
    wt = project[1]
    for spelled in (path, f"{wt}/{path}"):
        code, err = _hook(project, "Write", {"file_path": spelled, "content": "x"}, wt)
        assert code == 2, f"{spelled}: {err}"


_ALLOWED_COMMANDS = [
    f"cat {_OUT}/scripts/shared.sh",
    f"grep -rn shared {_OUT}/scripts",
    f"cp {_OUT}/scripts/shared.sh src/shared.sh",
    f"diff {_OUT}/scripts/shared.sh src/shared.sh > src/diff.txt",
    f"cd {_OUT} && git log --oneline -3",
    "cd src && echo x > ../notes.txt",
    "cd src/deep && touch ../../notes.txt && cd ../.. && rm notes.txt",
    "echo x > src/deep/../notes.txt",
    "mkdir -p src/build && cp src/a.txt src/build/../a.copy",
    "sed -i 's/../X/' src/a.txt",
    "rm -rf node_modules/.cache",
    "echo x > node_modules/.cache-note",
    "python3 -c \"open('src/deep/../a.txt','w').write('x')\"",
    "python3 scripts/publish-discussions.py list",
    "bash -n scripts/merge-and-hook.sh",
    "cat scripts/merge-and-hook.sh",
    "git add scripts/merge-and-hook.sh && git commit -m 'fix the merge-and-hook.sh message'",
    "python3 -m pytest tests/test_x.py -q 2>&1 | tail -20",
    "gh pr create --title t --body 'Run it with\nbash scripts/merge-and-hook.sh --pr 5'",
    "cat > src/notes.md <<'EOF'\nbash scripts/merge-and-hook.sh --pr 5\nEOF",
    "T=$(mktemp -d) && cd \"$T\" && echo x > notes.txt",
]


@pytest.mark.parametrize("command", _ALLOWED_COMMANDS)
def test_normal_day_stays_allowed(project, command):
    code, err = _bash(project, command)
    assert code == 0, err


@pytest.mark.parametrize(
    "path",
    ["src/new.py", "src/deep/../new.py", ".discussion-outbox/comment.md", "node_modules/pkg/index.js"],
)
def test_file_tool_inside_the_worktree_stays_allowed(project, path):
    wt = project[1]
    for spelled in (path, f"{wt}/{path}"):
        code, err = _hook(project, "Write", {"file_path": spelled, "content": "x"}, wt)
        assert code == 0, f"{spelled}: {err}"
