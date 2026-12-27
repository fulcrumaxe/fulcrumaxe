"""The guard on a worktree agent's calls: gaps closed, harmless commands let through.

Each case runs hooks/sandbox.py the way Claude Code does, with a made-up project.
Every command that is let through has its nearest harmful neighbours here too.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

import pytest

from testsupport.fixture_paths import FIXTURE_MAIN_REPO

REPO = Path(__file__).resolve().parent.parent
HOOK = REPO / "hooks" / "sandbox.py"
MAIN = FIXTURE_MAIN_REPO
WT = f"{MAIN}/.claude/worktrees/agent-a1"
SPAWN = "scripts/spawn-agent.sh"


@pytest.fixture()
def ask(tmp_path):
    def run(tool: str, tool_input: dict) -> str:
        """"" when the call is let through, else the line that refuses it."""
        env = dict(os.environ, SANDBOX_MAIN_REPO_ROOT=MAIN, HOME=str(tmp_path),
                   AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"))
        done = subprocess.run([sys.executable, str(HOOK)], capture_output=True, text=True, env=env, timeout=60,
                              input=json.dumps({"tool_name": tool, "tool_input": tool_input, "cwd": WT}))
        if done.returncode == 0:
            return ""
        assert done.returncode == 2, done.stderr
        return next(line for line in done.stderr.splitlines() if line.startswith("blocked by sandbox:"))

    return run


def bash(ask, command: str) -> str:
    return ask("Bash", {"command": command})


# ── gh api sends POST as soon as a field is given ────────────────────────────

API = "gh api repos/o/r/"
SILENT_POSTS = [
    API + "collaborators/m -f permission=admin",
    API + "actions/secrets/T -f encrypted_value=z",
    API + "branches/main/protection -f x=y",
    API + "issues/1/comments -F body=hi",
    API + "issues/1 --field state=closed",
    API + "issues/1 --raw-field state=closed",
    API + "issues/1 --field=state=closed",
    API + "issues/1 -fstate=closed",
    API + "issues/1 -iF state=closed",
    API + "hooks --input hook.json",
    API + "hooks --input=-",
    "gh api -f state=closed repos/o/r/issues/1",
    "gh api --jq .id repos/o/r/issues/1 -f state=closed",
    "timeout 30 " + API + "issues/1 -f state=closed",
    "bash -c '" + API + "issues/1 -f state=closed'",
    "echo $(" + API + "issues/1 -f state=closed)",
    "gh api graphql -f query='query{viewer{login}}' && " + API + "collaborators/m -f permission=admin",
    API + "collaborators/m -XPUT",
    API + "collaborators/m -X=DELETE",
    API + "collaborators/m -iXPUT",
    "gh api -f query='mutation{closeDiscussion(input:{discussionId:\"x\"}){clientMutationId}}' graphql",
]
READS = [
    API + "issues/1",
    API + "issues -X GET -f state=open",
    API + "issues --method GET -F per_page=100",
    API + "issues --method=get -f state=open",
    API + "issues -XGET -f state=open",
    API + "issues/1 -H 'Accept: application/vnd.github.raw'",
    API + "issues/1 -Hfoo:bar",
    API + "issues/1 -q .title",
    API + "issues/1 --jq '.labels[] | .name' --paginate",
    "gh api graphql -f query='query{repository(owner:\"o\",name:\"r\"){discussion(number:1){body}}}'",
    "gh api -f query='query{viewer{login}}' graphql",
    "grep -rn 'gh api repos/o/r/issues -f state=closed' scripts",
]


@pytest.mark.parametrize("command", SILENT_POSTS)
def test_a_post_without_the_method_spelled_out_is_refused(ask, command):
    assert bash(ask, command)


@pytest.mark.parametrize("command", READS)
def test_a_read_is_let_through(ask, command):
    assert bash(ask, command) == ""


# ── naming the spawn script is not running it ────────────────────────────────

NAMED_ONLY = [
    f"bash -n {SPAWN}",
    f"sh -n {SPAWN}",
    f"bash -xn {SPAWN}",
    "python3 -m py_compile fx_engine/trigger.py",
    f"python3 - <<'EOF'\nprint('see {SPAWN}'.upper())\nEOF",
    f"python3 - <<'EOF'\nimport re\ns = open('docs/a.md').read()\n"
    f"open('docs/a.md', 'w').write(re.sub('old', '{SPAWN}', s))\nEOF",
    f"python3 - <<'EOF' > notes.txt\nfrom pathlib import Path\nprint(Path('a.md').read_text().count('{SPAWN}'))\nEOF",
    f"python3 -c \"print('{SPAWN}')\"",
    f"python3 -c \"print(open('{SPAWN}').read()[:200])\"",
    "python3 -I -c \"import json; print(json.load(open('notes.json'))['fx_engine/trigger.py'])\"",
]
RUNS_IT = [
    f"bash {SPAWN}",
    f"sh ./{SPAWN} --role executor",
    f"bash -x {SPAWN}",
    f"bash -euo pipefail {SPAWN}",
    f"bash -- {SPAWN}",
    f"source {SPAWN}",
    f". {SPAWN}",
    "python3 fx_engine/trigger.py",
    "python3 -m pdb fx_engine/trigger.py",
    "python3 -m runpy fx_engine/trigger.py",
    f"env A=1 bash {SPAWN}",
    f"bash < {SPAWN}",
    f"bash /dev/stdin < {SPAWN}",
    f"bash -c '{SPAWN} --role executor'",
    f"bash -n -c 'x'; bash {SPAWN}",
    f"bash -n {SPAWN} && bash {SPAWN}",
    f"bash -n {SPAWN}; ./{SPAWN}",
    f"bash -n +n {SPAWN}",
    f"bash -o noexec +o noexec {SPAWN}",
    f"bash <<'EOF'\n{SPAWN}\nEOF",
    f"bash -n {SPAWN}\nbash <<'EOF'\n{SPAWN}\nEOF",
    f"bash -n {SPAWN}; echo $(bash {SPAWN})",
    f"python3 - <<'EOF'\nimport os\nos.system('bash {SPAWN}')\nEOF",
    f"python3 - <<'EOF'\nimport subprocess\nsubprocess.run(['{SPAWN}'])\nEOF",
    f"python3 - <<'EOF'\n__import__('os').system('{SPAWN}')\nEOF",
    f"python3 - <<'EOF'\nexec(open('x').read())  # {SPAWN}\nEOF",
    f"python3 - <<'EOF'\nimport re\nre.enum.sys.modules['os'].system('{SPAWN}')\nEOF",
    f"python3 - <<'EOF'\nrun = exec\nrun('{SPAWN}')\nEOF",
    f"python3 - <<EOF\nprint('$(bash {SPAWN})')\nEOF",
    f"python3 - <<'EOF' | bash\nprint('bash {SPAWN}')\nEOF",
    "cat <<'EOF' | python3 - fx_engine/trigger.py\nx\nEOF",
    "python3 -c \"import runpy; runpy.run_path('fx_engine/trigger.py')\"",
    f"python3 -I -c \"import os; os.execv('{SPAWN}', ['x'])\"",
]


@pytest.mark.parametrize("command", NAMED_ONLY)
def test_naming_the_spawn_script_is_let_through(ask, command):
    assert bash(ask, command) == ""


@pytest.mark.parametrize("command", RUNS_IT)
def test_running_the_spawn_script_is_refused(ask, command):
    assert "claude_spawn_forbidden" in bash(ask, command)


# ── the project's own virtualenv, run from a worktree ────────────────────────

RUNS_THE_VENV = [
    f"{MAIN}/.venv/bin/python3 -m pytest tests -q",
    f"{MAIN}/.venv/bin/python -m unittest discover tests",
    f"{MAIN}/.venv/bin/python3 scripts/tool.py",
    f"{MAIN}/.venv/bin/python3 -c 'print(1)'",
    f"{MAIN}/.venv/bin/python3.12 --version",
    f"{MAIN}/.venv/bin/pytest tests -q",
    f"{MAIN}/.venv/bin/pytest tests -q 2>&1 | tail -20",
    "../../../.venv/bin/python3 -m pytest tests -q",
]
STILL_A_WRITE = [
    f"{MAIN}/.venv/bin/python3 -m pip install requests",
    f"{MAIN}/.venv/bin/python3 -I -m pip install requests",
    f"{MAIN}/.venv/bin/python3 -m venv --clear {MAIN}/.venv",
    f"{MAIN}/.venv/bin/python3 -m ensurepip",
    f"{MAIN}/.venv/bin/pip install requests",
    f"rm {MAIN}/.venv/bin/python3",
    f"cp x {MAIN}/.venv/bin/python3",
    f"echo x > {MAIN}/.venv/bin/python3",
    f"{MAIN}/.venv/bin/python3 -c \"open('{MAIN}/x', 'w').write('y')\"",
    f"{MAIN}/.venv/bin/python3 scripts/tool.py {MAIN}/CLAUDE.md",
    f"{MAIN}/.venv/bin/pytest --junitxml={MAIN}/r.xml",
    f"{MAIN}/.venv/bin/other tests",
    f"{MAIN}/scripts/cleanup.sh",
]


@pytest.mark.parametrize("command", RUNS_THE_VENV)
def test_running_the_main_virtualenv_is_let_through(ask, command):
    assert bash(ask, command) == ""


@pytest.mark.parametrize("command", STILL_A_WRITE)
def test_changing_the_main_checkout_is_still_refused(ask, command):
    assert bash(ask, command)


# ── text about merging is not a merge ────────────────────────────────────────

MERGE = "gh api repos/o/r/pulls/271/merge -X PUT"
ABOUT_MERGING = [
    f"# never: {MERGE}\ngit status",
    f"git status  # not {MERGE}",
    "ls  # curl -X PUT https://api.github.com/repos/o/r/pulls/1/merge",
    f"gh pr comment 271 --body 'do not run {MERGE}'",
    f"gh pr comment 271 --body \"do not run {MERGE}\"",
    f"gh pr comment 271 --body='do not run {MERGE}'",
    "gh issue comment 3 -b 'the mergePullRequest call of gh api is for the Team Lead'",
    f"git commit -m 'explain why {MERGE} is refused'",
    f"gh pr create --title 'refuse {MERGE}' --body 'x'",
]
MERGES = [
    MERGE,
    f"{MERGE}  # as asked",
    f"gh pr comment 271 --body 'x' && {MERGE}",
    f"gh pr comment 271 --body \"$({MERGE})\"",
    f"gh pr comment 271 --body \"`{MERGE}`\"",
    f"gh pr comment 271 --body 'x'; bash -c '{MERGE}'",
    f"echo '#' && {MERGE}",
    f"echo a\\ #b; {MERGE}",
    f"echo ${{#x}}; {MERGE}",
    f"echo \"$(printf '%s' \" # \"; {MERGE})\"",
    f"bash <<'EOF'\n{MERGE}\nEOF",
    f"xargs -I{{}} {MERGE}",
    f"other-tool --body '{MERGE}'",
    "curl -X PUT https://api.github.com/repos/o/r/pulls/1/merge",
    "gh api graphql -f query='mutation{mergePullRequest(input:{pullRequestId:\"x\"}){clientMutationId}}'",
]


@pytest.mark.parametrize("command", ABOUT_MERGING)
def test_text_about_merging_is_let_through(ask, command):
    assert bash(ask, command) == ""


@pytest.mark.parametrize("command", MERGES)
def test_a_merge_is_refused(ask, command):
    assert bash(ask, command)


# ── against main's own answers ───────────────────────────────────────────────

# Harmless, but not on the closed list: left as main has them.
NOT_ON_THE_LIST = [
    f"bash scripts/lib/code-plane-pr.sh build --branch b {SPAWN}",
    f"bash -euo pipefail scripts/lib/code-plane-pr.sh build --branch b {SPAWN}",
    f"timeout 60 bash scripts/check.sh {SPAWN} 2>&1 | tail -5",
    f"python3 scripts/tool.py {SPAWN} fx_engine/trigger.py",
    f"cd scripts && python3 tool.py ../{SPAWN}",
    f"timeout 600 {MAIN}/.venv/bin/pytest tests -q 2>&1 | tail -20",
    f"cd ../../.. && {MAIN}/.venv/bin/pytest tests -q",
]

VENV = f"{MAIN}/.venv/bin/python"
TEXT_ONLY = [command for command in NAMED_ONLY
             if command.startswith(("python3 - ", "python3 -I -c", "python3 -m py_compile"))]

# The closed list: every command of the table that main refuses and this allows.
LIFTED = [
    f"bash -n {SPAWN}",
    f"sh -n {SPAWN}",
    f"bash -xn {SPAWN}",
    *TEXT_ONLY,
    *[command.replace("python3", python, 1) for command in TEXT_ONLY for python in ("python", "python3 -I")],
    # main refuses these for the virtualenv's path; a `-c` that only reads is on the list
    *[f"{python} -c \"print(open('{SPAWN}').read()[:200])\""
      for python in ("../../../.venv/bin/python", VENV, f"{VENV}3.12 -I")],
    *[command for command in RUNS_THE_VENV if "print(1)" not in command],  # main allows that one already
    *ABOUT_MERGING,
]

RUNPY = "-c \"import runpy; runpy.run_path('fx_engine/trigger.py')\""
PYTHONS = ["python", "python3.12", "python3.13t", "python3 -I", "/usr/bin/python3", ".venv/bin/python",
           "../../../.venv/bin/python", VENV, f"{VENV}3.12 -I", "/usr/bin/env python3", "uv run python",
           "sudo python3"]
FED_OR_WRAPPED = [
    f"cat fx_engine/trigger.py | {VENV}",
    f"{VENV} < fx_engine/trigger.py",
    f"command {VENV} fx_engine/trigger.py",
    f"{VENV} fx_engine/trigger.py",
    f"{VENV} <<'EOF'\nimport os\nos.system('bash {SPAWN}')\nEOF",
    f"uv run python {RUNPY}",
    f"sudo python3 {RUNPY}",
    f"python3.13t {RUNPY}",
    f"{VENV} {RUNPY}",
]
WRAPPERS = ["command ", "uv run ", "sudo ", "env ", "xargs ", "timeout 60 ", "nohup ", "A=1 "]
FOLLOWED = [f"; bash {SPAWN}", f" | bash {SPAWN}", " | python3", f" && {MERGE}", f"\nbash {SPAWN}"]
# What is appended after a `#` is still comment, so those lines are not extended.
ONE_LINERS = [command for command in LIFTED if "\n" not in command and "  # " not in command]

TABLE = sorted(set(
    NAMED_ONLY + RUNS_IT + RUNS_THE_VENV + STILL_A_WRITE + ABOUT_MERGING + MERGES + NOT_ON_THE_LIST + FED_OR_WRAPPED
    + [command.replace("python3", python) for command in NAMED_ONLY + RUNS_IT
       if command.startswith("python3") for python in PYTHONS]
    + [wrapper + command for wrapper in WRAPPERS for command in ONE_LINERS]
    + [command + then for command in ONE_LINERS for then in FOLLOWED]
))

# What main's guard answered for each command of the table (true: refused). Made by running
# main's hooks/sandbox.py, not written by hand:
#     PYTHONPATH=. python3 tests/test_guard_gaps.py <a checkout of main>
ANSWERS = REPO / "tests" / "guard_gaps_main_answers.json"


def test_only_the_closed_list_is_allowed_where_main_refuses(ask):
    main = json.loads(ANSWERS.read_text())["refused"]
    missing = [command for command in TABLE if command not in main]
    assert not missing, f"make {ANSWERS.name} again: {missing[:5]}"
    lifted = [command for command in TABLE if main[command] and not bash(ask, command)]
    assert sorted(lifted) == sorted(set(LIFTED))


# ── NotebookEdit is judged like Edit and Write ───────────────────────────────

def test_a_notebook_outside_the_worktree_is_refused(ask):
    for path in (f"{MAIN}/analysis.ipynb", "../../../analysis.ipynb"):
        assert "outside worktree" in ask("NotebookEdit", {"notebook_path": path, "new_source": "x"})


def test_a_notebook_in_the_worktree_is_let_through(ask):
    for path in (f"{WT}/analysis.ipynb", "notes/analysis.ipynb", "/tmp/analysis.ipynb"):
        assert ask("NotebookEdit", {"notebook_path": path, "new_source": "x"}) == ""


def test_every_place_that_registers_the_guard_names_notebook_edit():
    settings = json.loads((REPO / ".claude" / "settings.json").read_text())
    assert any(entry.get("matcher") == "NotebookEdit" and "hooks/sandbox.py" in entry["hooks"][0]["command"]
               for entry in settings["hooks"]["PreToolUse"])
    for name in ("scripts/install-sandbox-hook.sh", "scripts/audit-registered-hooks.sh",
                 "scripts/uninstall-engine.sh", "loop-bootstrap/bootstrap.sh"):
        assert '"NotebookEdit"' in (REPO / name).read_text(), name


def _write_main_answers(checkout: str) -> None:
    hook = Path(checkout).resolve() / "hooks" / "sandbox.py"
    with tempfile.TemporaryDirectory() as state:
        env = dict(os.environ, SANDBOX_MAIN_REPO_ROOT=MAIN, HOME=state, AUTONOMOUS_TEAM_STATE_DIR=state)
        refused = {}
        for command in TABLE:
            call = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": WT}
            done = subprocess.run([sys.executable, str(hook)], input=json.dumps(call), capture_output=True,
                                  text=True, env=env, timeout=60)
            assert done.returncode in (0, 2), done.stderr
            refused[command] = done.returncode == 2
    commit = subprocess.run(["git", "-C", checkout, "rev-parse", "HEAD"], capture_output=True, text=True,
                            check=True).stdout.strip()
    how = f"main's hooks/sandbox.py at {commit}, run by: PYTHONPATH=. python3 tests/test_guard_gaps.py <checkout>"
    ANSWERS.write_text(json.dumps({"how": how, "refused": refused}, indent=0) + "\n")


if __name__ == "__main__":
    _write_main_answers(sys.argv[1])
