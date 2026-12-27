"""A hung test is named, its child is shown and killed, and the run goes on."""

import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

HANGS = '''
import subprocess, threading

def test_waits_for_a_child():
    subprocess.run(["sh", "-c", "sleep 60; : FAKE_KEY=abc123 $0", "value-from-env"], capture_output=True)

def test_waits_inside_python():
    threading.Event().wait()

def test_swallows_everything():
    try:
        threading.Event().wait()
    except BaseException:
        pass

def test_shows_flags():
    subprocess.run(["sh", "-c", "sleep 60; :", "sh", "--password", "hunter2-zzz", "-H", "X-Api-Key: zzz-key-99"])

def test_after_them():
    pass
'''


def test_hung_tests_fail_and_the_rest_runs(tmp_path):
    (tmp_path / "test_hangs.py").write_text(HANGS)
    env = dict(os.environ, FX_HANG_AFTER="3", SOME_SETTING="value-from-env")
    r = subprocess.run(
        [sys.executable, "-m", "pytest", str(tmp_path / "test_hangs.py"), "-q", "--tb=short",
         "-p", "no:cacheprovider", "-p", "scripts.lib.pytest_hang_report"],
        cwd=ROOT, env=env, capture_output=True, text=True, timeout=45)
    out = r.stdout + r.stderr
    assert "4 failed, 1 passed" in out, out
    assert "hunter2-zzz" not in r.stderr and "zzz-key-99" not in r.stderr
    assert "test_hangs.py::test_waits_for_a_child has run for 3s" in out
    assert "test_hangs.py::test_waits_inside_python has run for 3s" in out
    listed = [line for line in r.stderr.splitlines() if line.startswith("child ")]
    assert any("sleep 60" in line for line in listed), out
    assert not any("abc123" in line or "value-from-env" in line for line in listed)
    assert "no child process" in out
