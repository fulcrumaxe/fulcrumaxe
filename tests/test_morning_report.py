"""The morning report puts the result first and stays short."""

import subprocess
import sys
from pathlib import Path

ENGINE = Path(__file__).resolve().parent.parent
SCRIPT = ENGINE / "scripts" / "lib" / "morning_report.py"
NEW_PROJECT = """===============================================================
Team Lead — Start the Day
## 0. Loop run-readiness
  ⚠️  loop-metrics.jsonl exists but last line unreadable
## Self-heal checks
  Status: GREEN — all self-heal checks passed, no manual intervention needed
## 3. Morning sweeps
    weekly usage: 566.9% of the plan
  Open PRs:
    (none)

  SPEC_READY Discussions (count):
    0 SPEC_READY (spawnable)

## 4. Today's Plan

  Plan: .autonomous-team/PLAN-2026-01-01.md
- (no PRs merged on 2025-12-31)
## 5. Plan staleness check
"""


def run(tmp_path, text, *args):
    log = tmp_path / "day.log"
    log.write_text(text, encoding="utf-8")
    done = subprocess.run([sys.executable, str(SCRIPT), str(log), *args],
                          capture_output=True, text=True, timeout=60)
    return done, log


def test_a_new_project_is_asked_what_to_build(tmp_path):
    done, log = run(tmp_path, NEW_PROJECT)
    lines = done.stdout.splitlines()
    assert done.returncode == 0
    assert lines[0] == "No plan and nothing open: tell me what you want to build."
    assert len(lines) <= 30
    assert str(log) in done.stdout
    assert "GREEN" not in done.stdout and "566.9" not in done.stdout
    assert "Problems: none found" in done.stdout
    assert "566.9" not in log.read_text(encoding="utf-8")


def test_open_work_and_real_problems_come_first_and_stay_short(tmp_path):
    prs = "".join(f"    #{n}: change {n}\n" for n in range(1, 21))
    warnings = "".join(f"  [WARN] check {n} failed\n" for n in range(1, 21))
    text = NEW_PROJECT.replace("    (none)\n", prs).replace("## Self-heal checks\n", "## Self-heal checks\n" + warnings)
    done, _ = run(tmp_path, text)
    lines = done.stdout.splitlines()
    assert lines[0] == "Next: 20 open pull request(s) to review or merge."
    assert len(lines) <= 30
    assert "[WARN] check 1 failed" in done.stdout and "more in the full log" in done.stdout


def test_an_unread_list_is_not_reported_as_empty(tmp_path):
    text = NEW_PROJECT.replace("    (none)\n", "    (gh pr list failed, exit 1: no network)\n")
    done, _ = run(tmp_path, text)
    assert done.stdout.startswith("Next: GitHub could not be read")
    assert "Open pull requests: not read" in done.stdout


def test_the_push_command_is_printed_whole_and_comes_first(tmp_path):
    command = "python3 -I /home/someone/" + "a-long-folder-name/" * 8 + "two_repo_gate.py push /home/someone/project"
    # As start-the-day.sh prints it: the message at the margin, the command indented.
    text = NEW_PROJECT + ("Two repositories: 3 engine or settings file(s) are not on the plans repository; " + "x" * 100
                          + "\n  Run: " + command + "\n")
    done, _ = run(tmp_path, text)
    assert done.stdout.splitlines()[0] == "Next: put the engine's files on the plans repository. Run: " + command
    assert "\n    Run: " + command + "\n" in done.stdout


def test_without_sweeps_nothing_is_claimed_about_open_work(tmp_path):
    done, _ = run(tmp_path, NEW_PROJECT, "--no-sweeps")
    assert done.stdout.startswith("Next: run without --no-sweeps")


def test_something_that_is_not_the_day_is_left_to_be_printed_whole(tmp_path):
    done, _ = run(tmp_path, "boom\n")
    assert done.returncode == 1 and not done.stdout
