"""The limit on agents at once holds when two starts run at the same moment."""

from __future__ import annotations

import importlib
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent


@pytest.fixture()
def fleet(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_FLEET_STATE_DIR", str(tmp_path / "fleet"))
    import fx_engine.fleet.concurrency as module

    yield importlib.reload(module)
    monkeypatch.undo()
    importlib.reload(module)


def cli(*words: str) -> int:
    return subprocess.run([sys.executable, "-m", "fx_engine.fleet.concurrency", *words],
                          cwd=REPO, capture_output=True, timeout=60).returncode


def test_six_of_six_holds_when_starts_race(fleet):
    for index in range(5):
        assert cli("register", "p", f"running-{index}", "executor", "0", "6") == 0
    with ThreadPoolExecutor(max_workers=4) as pool:
        codes = list(pool.map(lambda i: cli("register", "p", f"new-{i}", "executor", "0", "6"), range(4)))
    assert sorted(codes) == [0, 3, 3, 3]
    assert fleet.count_project_capped("p") == 6


def test_the_project_limit_counts_only_its_own_project_and_no_observed_rows(fleet):
    assert fleet.register("other", "a", "executor", pid=0, project_cap=1)
    assert fleet.register("p", fleet.AGENT_TOOL_ID_PREFIX + "1", "executor", pid=0)
    assert fleet.register("p", "a", "executor", pid=0, project_cap=1)
    assert fleet.register("p", "a", "executor", pid=0, project_cap=1), "the same start again is not a second one"
    assert not fleet.register("p", "b", "executor", pid=0, project_cap=1)
    assert fleet.register("p", fleet.AGENT_TOOL_ID_PREFIX + "2", "executor", pid=0, project_cap=1)


def test_without_a_project_limit_the_fleet_limit_still_applies(fleet):
    for index in range(fleet.DEFAULT_FLEET_CAP):
        assert cli("register", "p", f"a-{index}", "executor", "0") == 0
    assert cli("register", "p", "one-more", "executor", "0") == 1


def test_the_spawn_gate_hands_its_limit_to_the_count_that_cannot_be_raced():
    gate = (REPO / "scripts" / "pre-spawn-check.sh").read_text()
    assert 'register "$_PROJECT_NAME" "$_AGENT_ID" "$ROLE" "${CLAUDE_PID:-0}" "${_PER_PROJECT_CAP:-}"' in gate
