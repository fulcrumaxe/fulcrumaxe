"""A test run never uses the state folder of the shell it was started from."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent


def test_the_shells_state_folder_and_stats_db_are_replaced(tmp_path):
    code = (
        "import os, conftest\n"
        "print(os.environ['AUTONOMOUS_TEAM_STATE_DIR'])\n"
        "print(os.environ.get('STATS_DB_PATH', 'unset'))\n"
        "conftest.pytest_unconfigure(None)\n"
    )
    env = {**os.environ, "AUTONOMOUS_TEAM_STATE_DIR": str(tmp_path / "real-state"),
           "STATS_DB_PATH": str(tmp_path / "real.duckdb")}
    result = subprocess.run([sys.executable, "-c", code], cwd=REPO_ROOT, env=env,
                            capture_output=True, text=True, timeout=30)

    assert result.returncode == 0, result.stderr
    state_dir, stats_db = result.stdout.split()
    assert state_dir != str(tmp_path / "real-state")
    assert stats_db == "unset"
    assert not (tmp_path / "real-state").exists()
