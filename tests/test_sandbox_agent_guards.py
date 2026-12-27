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
    (main / "to-tmp").symlink_to("/tmp")
    (main / "to-worktree").symlink_to(wt / "src")
    (wt / ".env").symlink_to(main / ".autonomous-team" / "config.json")
    (wt / "data").symlink_to(main / "scripts")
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


@pytest.mark.parametrize(
    "command",
    [
        "gh discussion comment 5 --body text",
        "gh -R o/r discussion edit 5 --body text",
        "gh discussion create --title t --body b",
        "# don't\ngh discussion comment 5 --body 'text'",
    ],
)
def test_other_ways_to_change_a_discussion_are_refused(project, command):
    code, err = _bash(project, command)
    assert code == 2, err
    assert ".discussion-outbox/waiting" in err


def test_a_graphql_call_read_from_a_file_is_refused(project):
    code, err = _bash(project, "gh api graphql --input query.json")
    assert code == 2, err


@pytest.mark.parametrize(
    "command",
    [
        "gh discussion view 5",
        "gh discussion list",
        "gh discussion --help",
        "gh pr create --title t --body 'never `gh discussion comment` here'",
    ],
)
def test_discussion_reads_and_mentions_stay_allowed(project, command):
    code, err = _bash(project, command)
    assert code == 0, err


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
    "bash -euo pipefail scripts/merge-and-hook.sh --pr 5",
    "if true; then bash scripts/merge-and-hook.sh --pr 5; fi",
    "for n in 5; do ./scripts/merge-and-hook.sh --pr $n; done",
    "! python3 scripts/publish-discussions.py ready 5",
    f"cp --target-directory {_OUT}/scripts src/new.sh",
    f"mv --target-directory={_OUT}/scripts src/new.sh",
    f"# don't\necho x > {_OUT}/.autonomous-team/config.json",
    f"# it's here\nrm {_OUT}/.autonomous-team/config.json",
    f"cd src && python3 - <<'EOF'\nfrom pathlib import Path\np = Path('../{_OUT}/.autonomous-team/config.json')\np.write_text('x')\nEOF",
    # `/etc` exists on every host, so this one does not depend on the machine.
    f"python3 - <<'EOF'\nfor name in ['{_OUT}/etc/x']:\n    open(name, 'w').write('x')\nEOF",
]


# A link in the main checkout that points somewhere an agent may write: the
# link itself is still the main checkout's.
@pytest.mark.parametrize(
    "command",
    ["rm {main}/to-tmp", "rm {main}/to-worktree", "rm ../../../to-tmp", "mv ../../../to-worktree src/kept",
     "ln -sfn /tmp/x {main}/to-worktree"],
)
def test_a_link_in_the_main_checkout_is_judged_where_it_stands(project, command):
    code, err = _bash(project, command.format(main=project[0]))
    assert code == 2, err


@pytest.mark.parametrize(
    "command",
    ["rm .env", "rm -f {wt}/.env", "rm data", "rm -rf data", "unlink .env", "mv data kept", "mv {wt}/data {wt}/kept"],
)
def test_taking_a_link_away_in_the_worktree_stays_allowed(project, command):
    code, err = _bash(project, command.format(wt=project[1]))
    assert code == 0, err


@pytest.mark.parametrize(
    "command",
    [
        "rm -rf data/",
        "rm -rf {wt}/data/",
        "rm data/shared.sh",
        "rm data/*",
        "mv data/ kept",
        "echo x > .env",
        "sed -i s/a/b/ .env",
        "cp src/a.txt data",
        "mv -t data src/a.txt",
        "mv -vt data src/a.txt",
        "mv --target-directory data src/a.txt",
        "mv --target-directory=data src/a.txt",
    ],
)
def test_reaching_through_a_link_in_the_worktree_is_refused(project, command):
    code, err = _bash(project, command.format(wt=project[1]))
    assert code == 2, err


@pytest.mark.parametrize("name", ["to-tmp", "to-worktree"])
def test_the_file_tool_on_a_link_in_the_main_checkout_is_refused(project, name):
    main, wt, _ = project
    code, err = _hook(project, "Write", {"file_path": f"{main}/{name}", "content": "x"}, wt)
    assert code == 2, err


_ABS_WRITE = "open('{main}/x.txt', 'w').write('y')"
_HEREDOC = "python3 - <<'EOF'\n{body}\nEOF"


@pytest.mark.parametrize(
    "around",
    [
        "# don't\n{heredoc}",
        "echo \"it's\" && {heredoc}",
        "echo 'a \" b'\n{heredoc}",
        "python3 - <<'EOF' # don't\n{body}\nEOF",
        "echo \"one\n{heredoc}\ntwo\"",
    ],
    ids=["comment", "apostrophe", "quote", "marker-line", "quote-closing-after"],
)
def test_a_quote_near_a_heredoc_does_not_end_the_check(project, around):
    body = _ABS_WRITE.format(main=project[0])
    code, err = _bash(project, around.format(heredoc=_HEREDOC.format(body=body), body=body))
    assert code == 2, err


def test_a_very_long_payload_does_not_end_the_check(project):
    body = "p = Path('x')" + " / 'y'" * 4000 + "\n" + _ABS_WRITE.format(main=project[0])
    code, err = _bash(project, _HEREDOC.format(body=body))
    assert code == 2, err


@pytest.mark.parametrize(
    "command",
    [
        "cd src\ngh api graphql --input q.json",
        "if true; then gh api graphql --input q.json; fi",
        "for n in 1; do gh discussion comment $n --body x; done",
        "if gh discussion edit 5 --body x; then echo ok; fi",
    ],
)
def test_discussion_commands_on_later_lines_and_in_blocks(project, command):
    code, err = _bash(project, command)
    assert code == 2, err


def test_an_error_in_the_added_checks_leaves_the_older_ones_standing(monkeypatch):
    from hooks import sandbox_rules as rules

    def boom(*_args, **_kwargs):
        raise RuntimeError("forced")

    for name in ("_shell_lines", "_cwd_after", "_drop_quoted_comments", "_tokenize_shell_command_missing"):
        monkeypatch.setattr(rules, name, boom, raising=False)
    monkeypatch.setattr(os.path, "islink", boom)
    monkeypatch.setattr(os.path, "lexists", boom)
    main = str(rules.MAIN_REPO_ROOT)
    wt = rules._WORKTREE_PREFIXES[0] + "guard-error-test"
    for command in (
        f"echo x > {main}/notes.txt",
        f"rm {main}/notes.txt",
        "gh pr merge 5",
        _HEREDOC.format(body=_ABS_WRITE.format(main=main)),
    ):
        assert not rules.classify_bash(command, wt).allow, command
    assert not rules.classify_path_write(f"{main}/notes.txt", wt).allow


# Edits whose text holds `..` without writing there.
_EDITS = {
    "rewrite-an-import": "python3 - <<'EOF'\np = 'src/a.ts'\ns = open(p).read()\nopen(p, 'w').write(s.replace('from \"../parts/api\"', 'from \"../parts/http\"'))\nEOF",
    "str-replace":"python3 -c \"p='src/a.ts'; s=open(p).read(); open(p,'w').write(s.replace('../', './'))\"",
    "sys-path": "python3 - <<'EOF'\nopen('src/t.py', 'w').write('import sys\\nsys.path.insert(0, \"..\")\\n')\nEOF",
    "cd-then-write-parent": "cd src/deep && python3 - <<'EOF'\nopen('../gen.py', 'w').write('x')\nEOF",
    "read-main-write-here": "python3 - <<'EOF'\ns = open('../../../scripts/shared.sh').read()\nopen('src/copy.sh', 'w').write(s)\nEOF",
}


@pytest.mark.parametrize("command", _EDITS.values(), ids=_EDITS.keys())
def test_an_edit_that_only_mentions_dotdot_stays_allowed(project, command):
    code, err = _bash(project, command)
    assert code == 0, err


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
    "tee /dev/stderr < src/a.txt",
    "ln -sfn ../src src/deep/link",
    "bash -euo pipefail scripts/preflight.sh",
    "# don't stop\nls src",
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
