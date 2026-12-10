"""run-pr-tests.sh on an installed customer repo runs the project's own tests.

Each test builds a tiny git repo holding a copy of the script, runs it with
--pr-head-sha / --changed-files-from (so no `gh` call is made) and reads the
JSON manifest. The marker for "customer repo" is
.autonomous-team/engine-install.json; without it the engine routing is used.
"""
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parent.parent
LIB = ENGINE / "scripts" / "lib"


def _git(root, *args):
    subprocess.run(["git", "-C", str(root), *args], check=True,
                   capture_output=True,
                   env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                        "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"})


@pytest.fixture
def repo(tmp_path):
    root = tmp_path / "proj"
    (root / "scripts" / "lib").mkdir(parents=True)
    shutil.copy(ENGINE / "scripts" / "run-pr-tests.sh", root / "scripts")
    for name in ("repo-resolve.sh", "worktree-ground-check.sh", "project_test_command.py"):
        shutil.copy(LIB / name, root / "scripts" / "lib")
    _git(root, "init", "-q")
    return root


def _stamp(root):
    d = root / ".autonomous-team"
    d.mkdir(exist_ok=True)
    (d / "engine-install.json").write_text('{"layout": 1}')


def _run(root, files, extra_env=None):
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "--allow-empty", "-m", "fixture")
    sha = subprocess.run(["git", "-C", str(root), "rev-parse", "HEAD"],
                         capture_output=True, text=True, check=True).stdout.strip()
    flist = root.parent / "files.txt"
    flist.write_text("\n".join(files) + "\n")
    env = {**os.environ, "AUTONOMOUS_TEAM_REPO": "test/repo",
           "FLAKY_HISTORY_PATH": str(root.parent / "flaky.jsonl"),
           "RUN_PR_TESTS_PROJECT_TIMEOUT": "60", **(extra_env or {})}
    p = subprocess.run(
        ["bash", str(root / "scripts" / "run-pr-tests.sh"), "1",
         "--pr-head-sha", sha, "--changed-files-from", str(flist)],
        cwd=root, capture_output=True, text=True, env=env, timeout=120)
    out = p.stdout
    manifest = json.loads(out[out.rfind('{"routing"'):]) if '{"routing"' in out else None
    return p, manifest


needs_node = pytest.mark.skipif(shutil.which("node") is None or shutil.which("npm") is None,
                                reason="node/npm not installed")


def _node_project(root, passing):
    (root / "package.json").write_text(json.dumps(
        {"name": "x", "version": "1.0.0", "scripts": {"test": "node --test"}}))
    (root / "src").mkdir()
    (root / "src" / "a.js").write_text("exports.one = () => 1;\n")
    (root / "a.test.js").write_text(
        "const t = require('node:test'); const assert = require('node:assert');\n"
        "t('one', () => assert.strictEqual(require('./src/a').one(), %s));\n"
        % ("1" if passing else "2"))


@needs_node
def test_node_pass(repo):
    _stamp(repo)
    _node_project(repo, True)
    p, m = _run(repo, ["src/a.js"])
    assert p.returncode == 0, p.stderr + p.stdout
    assert m["routing"] == [{"file": "src/a.js", "suite": "project-tests"}]
    assert [t["command"] for t in m["tests_run"]] == ["npm test"]
    assert m["tests_run"][0]["exit_code"] == 0
    assert m["project_tests"]["arm"] == "node"


@needs_node
def test_node_fail(repo):
    _stamp(repo)
    _node_project(repo, False)
    p, m = _run(repo, ["src/a.js"])
    assert p.returncode != 0
    assert p.returncode != 6
    assert m["tests_run"][0]["exit_code"] != 0


def test_node_lockfile_selects_install_and_tool(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"echo hi"}}')
    cases = [("package-lock.json", ["npm", "ci"], "npm"),
             ("pnpm-lock.yaml", ["pnpm", "install", "--frozen-lockfile"], "pnpm"),
             ("yarn.lock", ["yarn", "install", "--frozen-lockfile"], "yarn")]
    for lock, install, tool in cases:
        for other in ("package-lock.json", "pnpm-lock.yaml", "yarn.lock"):
            (repo / other).unlink(missing_ok=True)
        (repo / lock).write_text("")
        d = json.loads(subprocess.run(
            [sys.executable, "-I", str(LIB / "project_test_command.py"), str(repo)],
            capture_output=True, text=True, check=True).stdout)
        assert d["install"] == install and d["test"] == [tool, "test"]


def test_npm_placeholder_is_no_tests(repo):
    _stamp(repo)
    (repo / "package.json").write_text(json.dumps(
        {"scripts": {"test": 'echo "Error: no test specified" && exit 1'}}))
    p, m = _run(repo, ["src/a.js"])
    assert p.returncode == 0
    assert m["routing"] == [{"file": "src/a.js", "suite": None}]
    assert m["tests_run"] == []
    assert m["project_tests"]["detected"] is False
    assert "declares no tests" in p.stderr


def test_python_project(repo):
    pytest.importorskip("pytest")
    _stamp(repo)
    (repo / "tests").mkdir()
    (repo / "tests" / "test_a.py").write_text("def test_a():\n    assert True\n")
    p, m = _run(repo, ["pkg/a.py"])
    assert p.returncode == 0, p.stderr + p.stdout
    assert m["routing"][0]["suite"] == "project-tests"
    assert m["tests_run"][0]["command"] == "python3 -m pytest -q"
    assert m["project_tests"]["arm"] == "python"


def test_python_project_failing(repo):
    _stamp(repo)
    (repo / "pytest.ini").write_text("[pytest]\n")
    (repo / "test_b.py").write_text("def test_b():\n    assert False\n")
    p, m = _run(repo, ["b.py"])
    assert p.returncode == 1
    assert m["tests_run"][0]["exit_code"] == 1


def test_config_override_wins_over_package_json(repo):
    _stamp(repo)
    (repo / "package.json").write_text('{"scripts":{"test":"exit 1"}}')
    (repo / ".autonomous-team" / "config.json").write_text(json.dumps(
        {"tests": {"command": ["sh", "-c", "echo $AUTONOMOUS_TEAM_STATE_DIR > state.txt"]}}))
    p, m = _run(repo, ["x.txt"])
    assert p.returncode == 0, p.stderr
    assert m["project_tests"]["arm"] == "config"
    assert m["tests_run"][0]["command"].startswith("sh -c")
    # same scratch state dir handling as the engine suites
    assert (repo / "state.txt").read_text().strip() not in ("", str(Path.home()))


def test_config_command_must_be_argv_list(repo):
    _stamp(repo)
    (repo / ".autonomous-team" / "config.json").write_text(
        json.dumps({"tests": {"command": "npm test"}}))
    p, m = _run(repo, ["x.txt"])
    assert p.returncode == 1
    assert "argv list" in p.stderr


def test_no_tests_at_all_keeps_unrouted_and_says_so(repo):
    _stamp(repo)
    (repo / "README.md").write_text("hi\n")
    p, m = _run(repo, ["README.md"])
    assert p.returncode == 0
    assert m["routing"] == [{"file": "README.md", "suite": None}]
    assert m["tests_run"] == []
    assert "no suite claims: README.md" in p.stderr
    assert "declares no tests" in p.stderr
    assert m["project_tests"]["detected"] is False


def test_engine_repo_routing_unchanged(repo):
    # No install stamp: the engine's own layout. A package.json with a real
    # test script must NOT be picked up, and the manifest has no project_tests.
    (repo / "package.json").write_text('{"scripts":{"test":"exit 1"}}')
    (repo / "tests").mkdir()
    (repo / "tests" / "test_x.sh").write_text("exit 0\n")
    p, m = _run(repo, ["package.json", "tests/test_x.sh", "src/a.js"])
    assert "project_tests" not in m
    assert m["routing"] == [
        {"file": "package.json", "suite": None},
        {"file": "tests/test_x.sh", "suite": "bash tests/test_x.sh"},
        {"file": "src/a.js", "suite": None},
    ]
    assert [t["command"] for t in m["tests_run"]] == ["bash tests/test_x.sh"]
