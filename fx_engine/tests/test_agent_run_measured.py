"""One row per real agent, with what its own transcript says."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import duckdb
import pytest

from fx_engine import agent_measure, agent_run_measured, agent_run_tracker
from fx_engine.tests.transcripts import BEGIN, said, told, write

ENGINE = Path(__file__).resolve().parents[2]
SONNET, OPUS = "model-a", "model-b"


@pytest.fixture
def store(tmp_path, monkeypatch) -> Path:
    path = tmp_path / "stats.duckdb"
    monkeypatch.setattr(agent_run_tracker, "_db_path", lambda: path)
    return path


def rows(path: Path, sql: str) -> list[tuple]:
    conn = duckdb.connect(str(path))
    try:
        return conn.execute(sql).fetchall()
    finally:
        conn.close()


def first_stretch() -> list[dict]:
    """60 s of work; the first answer is written as two lines."""
    return [told(0), said(10, "a1", SONNET, (1, 2, 3, 4)), said(12, "a1", SONNET),
            told(20), said(60, "a2", OPUS, (2, 20, 200, 0))]


def test_an_answer_counts_once_and_its_last_line_wins(tmp_path):
    got = agent_measure.measure(str(write(tmp_path / "t.jsonl", first_stretch())))
    assert (got["answers"], got["input"], got["output"], got["cache_read"], got["cache_write"]) \
        == (2, 3, 30, 300, 5)
    assert got["models"][SONNET]["output"] == 10 and got["models"][OPUS]["cache_read"] == 200
    assert (got["end"] - got["start"], got["active_s"]) == (60, 60)
    assert got["start"] == BEGIN.timestamp()


def test_long_waits_are_not_work(tmp_path):
    records = [told(0), told(600), told(4000)]  # 600 s counts 300, 3400 s counts nothing
    got = agent_measure.measure(str(write(tmp_path / "t.jsonl", records)))
    assert (got["active_s"], got["answers"], got["model"]) == (300, 0, None)


def test_a_half_written_last_line_is_left_out(tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch(), tail='{"timestamp": "2026-03-01T13')
    assert agent_measure.measure(str(path))["end"] - BEGIN.timestamp() == 60


@pytest.mark.parametrize("content", [None, "", "not json\n"])
def test_nothing_readable_measures_nothing(tmp_path, content):
    path = tmp_path / "t.jsonl"
    if content is not None:
        path.write_text(content)
    assert agent_measure.measure(str(path)) is None


def test_a_resumed_agent_keeps_one_row(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    assert agent_run_measured.record_stopped("aaa1", str(path), "plugin:executor", discussion=7)
    write(path, first_stretch() + [told(5000), said(5030, "a3", SONNET)])
    assert agent_run_measured.record_stopped("aaa1", str(path), "executor")
    assert rows(store, "SELECT real_agent_id, role, discussion, total_turns, output_tok, "
                       "cache_read, duration_s, active_s, model FROM agent_run") \
        == [("aaa1", "executor", 7, 3, 40, 400, 5030.0, 90.0, SONNET)]
    models = json.loads(rows(store, "SELECT model_usage FROM agent_run")[0][0])
    assert {m: v["answers"] for m, v in models.items()} == {SONNET: 2, OPUS: 1}


def test_two_agents_at_once_are_two_rows(store, tmp_path):
    for agent in ("aaa1", "bbb2"):
        path = write(tmp_path / f"{agent}.jsonl", first_stretch())
        assert agent_run_measured.record_stopped(agent, str(path), "executor")
    assert rows(store, "SELECT count(*), count(DISTINCT real_agent_id) FROM agent_run") == [(2, 2)]


def test_the_spawn_wrappers_open_row_is_the_one_filled(store, tmp_path):
    agent_run_tracker.start_run("executor-7-1", "executor", discussion=7, event_id="executor-7-1")
    path = write(tmp_path / "t.jsonl", first_stretch())
    agent_run_measured.record_stopped("aaa1", str(path), "", event_id="executor-7-1")
    # A second agent that read the same tag does not take the first one's row.
    agent_run_measured.record_stopped("bbb2", str(path), "", event_id="executor-7-1")
    assert rows(store, "SELECT agent_id, real_agent_id FROM agent_run ORDER BY 1") \
        == [("bbb2", "bbb2"), ("executor-7-1", "aaa1")]


def test_a_completion_adds_to_the_measured_row_only_what_it_knows(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    agent_run_measured.record_stopped("aaa1", str(path), "executor")
    agent_run_tracker.complete_run("executor-0-aaa1", verdict="done", model="some-default",
                                   input_tok=999, output_tok=999, real_agent_id="aaa1")
    assert rows(store, "SELECT verdict, model, input_tok, output_tok, duration_s FROM agent_run") \
        == [("done", SONNET, 3, 30, 60.0)]


def test_a_completion_of_an_unmeasured_agent_writes_its_row_as_before(store):
    agent_run_tracker.complete_run("executor-0-zzz", verdict="done", role="executor",
                                   real_agent_id="zzz")
    assert rows(store, "SELECT agent_id, verdict, model FROM agent_run") \
        == [("executor-0-zzz", "done", None)]


def test_old_rows_stay_and_carry_no_measured_date(store, tmp_path):
    agent_run_tracker.complete_run("old-row", verdict="pass", role="executor", input_tok=5)
    conn = duckdb.connect(str(store))
    agent_run_measured.ensure_schema(conn)  # widens the columns of a store with rows in it
    assert agent_run_measured.measured_from(conn) is None
    conn.close()
    path = write(tmp_path / "t.jsonl", [said(0, "a1", SONNET, (1, 1, 3_000_000_000, 0))])
    agent_run_measured.record_stopped("aaa1", str(path), "executor")
    assert rows(store, "SELECT agent_id, input_tok, cache_read, measured_at IS NULL "
                       "FROM agent_run ORDER BY agent_id") \
        == [("aaa1", 1, 3_000_000_000, False), ("old-row", 5, None, True)]


def test_a_started_agent_with_no_stop_has_its_end_not_seen(store, tmp_path):
    agent_run_measured.record_seen("aaa1", "plugin:code-reviewer")
    agent_run_measured.record_seen("bbb2", "executor")
    path = write(tmp_path / "t.jsonl", first_stretch())
    agent_run_measured.record_stopped("bbb2", str(path), "executor")
    conn = duckdb.connect(str(store))
    assert [r[:2] for r in agent_run_measured.end_not_seen(conn)] == [("aaa1", "code-reviewer")]
    conn.close()
    # Nothing open is left in agent_run, where open rows count against spawn limits.
    assert rows(store, "SELECT count(*) FROM agent_run WHERE end_ts IS NULL") == [(0,)]


def _env(tmp_path: Path) -> dict:
    env = {k: v for k, v in os.environ.items()
           if k not in ("STATS_DB_PATH", "PYTEST_CURRENT_TEST", "FX_REAL_AGENT_ID")}
    env.update(AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"), HOME=str(tmp_path / "home"),
               AUTONOMOUS_FLEET_STATE_DIR=str(tmp_path / "fleet"))
    return env


def test_the_stop_hook_records_an_agent_that_gave_no_report(tmp_path):
    session = tmp_path / "claude" / "project.with.dots" / "s1"
    write(session / "subagents" / "agent-aaa1.jsonl", first_stretch())
    payload = {"hook_event_name": "SubagentStop", "session_id": "s1", "agent_id": "aaa1",
               "agent_type": "plugin:executor", "transcript_path": f"{session}.jsonl",
               "last_assistant_message": "stopped early"}
    env = _env(tmp_path)
    env.update(SUBAGENT_STOP_DRY_RUN="1", SUBAGENT_STOP_ARGS_FILE=str(tmp_path / "args.json"),
               SUBAGENT_STOP_REPO_ROOT_OVERRIDE=str(tmp_path / "project"))
    subprocess.run(["bash", str(ENGINE / "scripts" / "subagent-stop-hook.sh")], check=True,
                   input=json.dumps(payload), text=True, env=env, timeout=90,
                   capture_output=True)
    assert rows(tmp_path / "state" / "stats.duckdb",
                "SELECT real_agent_id, role, output_tok, total_turns FROM agent_run") \
        == [("aaa1", "executor", 30, 2)]


def test_the_linked_hook_notes_the_agent_as_started(tmp_path):
    payload = {"tool_name": "Agent", "tool_use_id": "toolu_1",
               "tool_input": {"subagent_type": "executor"}, "tool_response": {"agentId": "aaa1"}}
    done = subprocess.run(["bash", str(ENGINE / "scripts" / "hooks" / "engine-agent-linked.sh")],
                          input=json.dumps(payload), text=True, env=_env(tmp_path), timeout=60,
                          capture_output=True)
    assert (done.returncode, done.stdout) == (0, "")
    assert rows(tmp_path / "state" / "stats.duckdb",
                "SELECT real_agent_id, role FROM agent_seen") == [("aaa1", "executor")]
