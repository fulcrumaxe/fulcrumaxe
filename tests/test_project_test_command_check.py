"""`project_test_command.py ROOT check`: what a person is told about their tests."""
import json
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "lib" / "project_test_command.py"
EXAMPLE = '"tests": {"command": ["npm", "test"]}'


def check(root, config=None, files=(), commit=True, mode="check"):
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    if config is not None:
        (root / ".autonomous-team").mkdir()
        (root / ".autonomous-team" / "config.json").write_text(config, encoding="utf-8")
    for name in files:
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text("")
    if commit:
        git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "base"], check=True)
    return subprocess.run([sys.executable, str(SCRIPT), str(root), mode],
                          capture_output=True, text=True, timeout=30)


def test_an_uncommitted_command_is_pointed_out(tmp_path):
    p = check(tmp_path, '{"tests": {"command": ["make", "test"]}}', commit=False)
    assert p.returncode == 0 and "not committed yet" in p.stdout


@pytest.mark.parametrize("config,said", [
    ("\ufeff{}", "byte order mark"), ("{not json", "not valid JSON"), ("[]", "not a JSON object"),
])
def test_what_is_wrong_with_the_file_is_named(tmp_path, config, said):
    p = check(tmp_path, config, mode="config")
    assert p.returncode == 2 and said in p.stderr and "Traceback" not in p.stderr


def test_an_unreadable_file_is_named_so(tmp_path):
    (tmp_path / ".autonomous-team" / "config.json").mkdir(parents=True)
    p = subprocess.run([sys.executable, str(SCRIPT), str(tmp_path), "config"],
                       capture_output=True, text=True, timeout=30)
    assert p.returncode == 2 and "cannot be read" in p.stderr


def test_no_tests_says_so_and_how_to_set_one(tmp_path):
    p = check(tmp_path, "{}")
    assert p.returncode == 0
    assert "declares no tests" in p.stdout and EXAMPLE in p.stdout
    assert ".autonomous-team/config.json" in p.stdout


@pytest.mark.parametrize("config", [
    '{"tests": {"command": "npm test"}}', '{"tests": {"command": []}}',
    '{"tests": "npm test"}', "{not json", "[]",
])
def test_a_form_the_gate_cannot_read_is_one_message_and_exit_2(tmp_path, config):
    p = check(tmp_path, config)
    assert p.returncode == 2
    assert "Traceback" not in p.stderr
    assert p.stderr.count("\n") == 1 and ".autonomous-team/config.json" in p.stderr


@pytest.mark.parametrize("config,files", [
    ('{"tests": {"command": ["make", "test"]}}', ()),
    (None, ("tests/test_x.py",)),
])
def test_a_usable_command_is_silent(tmp_path, config, files):
    p = check(tmp_path, config, files)
    assert (p.returncode, p.stdout, p.stderr) == (0, "", "")


def _run_verb(root, command):
    check(root, json.dumps({"tests": {"command": command}}))
    return subprocess.run([sys.executable, str(SCRIPT), str(root), "run"],
                          capture_output=True, text=True)


def test_run_fails_when_the_projects_tests_fail(tmp_path):
    assert _run_verb(tmp_path, ["sh", "-c", "exit 3"]).returncode == 1


def test_run_runs_the_command_in_the_project(tmp_path):
    assert _run_verb(tmp_path, ["sh", "-c", "touch ran-here"]).returncode == 0
    assert (tmp_path / "ran-here").exists()
