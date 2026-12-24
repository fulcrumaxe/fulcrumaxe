"""`project_test_command.py ROOT check`: what a person is told about their tests."""
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "lib" / "project_test_command.py"
EXAMPLE = '{"tests": {"command": ["npm", "test"]}}'


def check(root, config=None, files=()):
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    if config is not None:
        (root / ".autonomous-team").mkdir()
        (root / ".autonomous-team" / "config.json").write_text(config)
    for name in files:
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text("")
    return subprocess.run([sys.executable, str(SCRIPT), str(root), "check"],
                          capture_output=True, text=True, timeout=30)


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
