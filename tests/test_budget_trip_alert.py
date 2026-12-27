"""The cost-spike trip is announced whether or not the budget check could be switched on."""

import os
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent


@pytest.mark.parametrize("fails", [False, True])
def test_the_alert_says_whether_the_check_was_switched_on(tmp_path, fails):
    lines = (ROOT / "scripts" / "team-lead-iteration.sh").read_text().splitlines()
    first = next(i for i, line in enumerate(lines) if "if TRIP_ERR=" in line)
    last = next(i for i in range(first, len(lines)) if "cost-spike-auto-trip" in lines[i])
    (tmp_path / "rotate-team-log.sh").write_text('printf "%s\\n" "$2" > "$(dirname "$0")/comment"\n')
    python = tmp_path / "python3"
    python.write_text(f'#!/bin/sh\necho "error: {tmp_path}/repo/config.json is not valid JSON" >&2\n'
                      f"exit {int(fails)}\n")
    python.chmod(0o755)

    script = "set -euo pipefail\nlog() { :; }\n" + "\n".join(lines[first:last + 1])
    subprocess.run(["bash", "-c", script], check=True,
                   env=dict(os.environ, PATH=f"{tmp_path}:{os.environ['PATH']}",
                            REPO_ROOT=f"{tmp_path}/repo", SCRIPT_DIR=str(tmp_path)))

    comment = (tmp_path / "comment").read_text()
    assert "ALERT cost-spike-auto-trip" in comment
    if fails:
        assert "could not switch the budget check on: error: config.json is not valid JSON" in comment
    else:
        assert "gates.budget_check=true" in comment
