"""One row per real agent, with what its own transcript says."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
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


def test_a_model_name_is_kept_only_if_it_looks_like_one(tmp_path):
    records = [said(0, "a1", "bad name; rm"), said(1, "a2", "x" * 101),
               said(2, "a3", "vendor/model-1:2[1m]")]
    got = agent_measure.measure(str(write(tmp_path / "t.jsonl", records)))
    assert sorted(got["models"]) == ["unknown", "vendor/model-1:2[1m]"]


def test_an_impossible_count_is_not_measured_and_leaves_no_row(store, tmp_path):
    path = write(tmp_path / "t.jsonl", [said(0, "a1", SONNET, (2**70, 1, 1, 1))])
    assert agent_run_measured.record("stopped", "aaa1", transcript=str(path), role="x") is False
    agent_run_tracker.complete_run("executor-0-bbb", role="executor", input_tok=2**70)
    assert rows(store, "SELECT agent_id, input_tok, end_ts IS NULL FROM agent_run") \
        == [("executor-0-bbb", None, False)]


def test_a_write_that_can_never_work_is_dropped_after_a_few_tries(store, tmp_path):
    assert not agent_run_measured.record("stopped", "aaa1", role="x",
                                         transcript=str(tmp_path / "gone.jsonl"))
    for _ in range(agent_run_measured.MAX_TRIES - 1):
        assert agent_run_measured.recount_pending() == 0
    assert agent_run_measured.pending() == []
    left = list((tmp_path / "agent-stats-pending").iterdir())
    assert [p.name for p in left] == ["stopped-aaa1.dropped"]


def test_notes_are_private_and_only_regular_files_are_read(store, tmp_path):
    agent_run_measured.record("stopped", "aaa1", role="x", transcript=str(tmp_path / "no"))
    folder = tmp_path / "agent-stats-pending"
    assert folder.stat().st_mode & 0o777 == 0o700
    assert (folder / "stopped-aaa1.json").stat().st_mode & 0o777 == 0o600
    (folder / "stopped-aaa1.json").unlink()
    elsewhere = write(tmp_path / "elsewhere.json", [{"kind": "seen", "agent_id": "bbb2"}])
    (folder / "seen-bbb2.json").symlink_to(elsewhere)
    os.mkfifo(folder / "seen-ccc3.json")
    assert agent_run_measured.recount_pending() == 0
    assert list(folder.iterdir()) == [] and elsewhere.exists()


def test_a_number_too_large_for_its_column_is_left_out(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    assert agent_run_measured.record_stopped("aaa1", str(path), "x", discussion=2**40, pr=7)
    assert rows(store, "SELECT discussion, pr FROM agent_run") == [(None, 7)]


def test_a_write_that_fails_half_way_leaves_no_row(store, tmp_path, monkeypatch):
    path = write(tmp_path / "t.jsonl", first_stretch())
    broken = agent_measure.measure(str(path))
    broken["models"] = {"m": object()}  # fails between the insert and the update
    monkeypatch.setattr(agent_measure, "measure", lambda _, **__: broken)
    with pytest.raises(TypeError):
        agent_run_measured.record_stopped("aaa1", str(path), "executor")
    assert rows(store, "SELECT count(*) FROM agent_run") == [(0,)]


def test_a_store_held_by_another_writer_is_recounted_later(store, tmp_path, monkeypatch):
    path = write(tmp_path / "t.jsonl", first_stretch())
    holder = subprocess.Popen(
        [sys.executable, "-c",
         "import duckdb,sys; c = duckdb.connect(sys.argv[1]); print(1, flush=True); "
         "sys.stdin.read()", str(store)],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline() == "1\n"
        monkeypatch.setattr(agent_run_measured.time, "sleep", lambda _: None)
        with pytest.raises(duckdb.IOException):
            agent_run_measured.record("stopped", "aaa1", transcript=str(path), role="executor")
        assert agent_run_measured.recount_pending() == 0
        assert [p.name for p in agent_run_measured.pending()] == ["stopped-aaa1.json"]
    finally:
        holder.communicate(timeout=30)
    assert agent_run_measured.recount_pending() == 1
    assert rows(store, "SELECT real_agent_id, output_tok FROM agent_run") == [("aaa1", 30)]
    assert agent_run_measured.pending() == []


def test_a_completion_without_the_real_id_keeps_the_measured_numbers(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    agent_run_measured.record_stopped("aaa1", str(path), "executor", event_id="executor-7-1")
    key = rows(store, "SELECT agent_id FROM agent_run")[0][0]
    agent_run_tracker.complete_run(key, verdict="done", model="some-default",
                                   input_tok=0, output_tok=0, duration_s=0.0)
    assert rows(store, "SELECT verdict, model, input_tok, output_tok, duration_s FROM agent_run") \
        == [("done", SONNET, 3, 30, 60.0)]


def test_a_completion_with_no_tokens_stores_none_not_zero(store):
    agent_run_tracker.complete_run("executor-0-zzz", verdict="done", role="executor",
                                   input_tok=0, output_tok=0, cache_read=0)
    assert rows(store, "SELECT input_tok, output_tok, cache_read FROM agent_run") \
        == [(None, None, None)]


def test_the_transcript_search_follows_no_link(tmp_path):
    sys.path.insert(0, str(ENGINE / "scripts" / "lib"))
    try:
        import subagent_payload
    finally:
        sys.path.pop(0)
    session = tmp_path / "s1"
    elsewhere = write(tmp_path / "elsewhere" / "agent-aaa1.jsonl", first_stretch())
    (session / "subagents").mkdir(parents=True)
    (session / "subagents" / "loop").symlink_to(session)
    (session / "subagents" / "away").symlink_to(elsewhere.parent)
    (session / "subagents" / "agent-aaa1.jsonl").symlink_to(elsewhere)
    find = subagent_payload.find_own_transcript
    assert find(f"{session}.jsonl", "aaa1", "", "") == ""
    real = write(session / "subagents" / "deeper" / "agent-aaa1.jsonl", first_stretch())
    assert find(f"{session}.jsonl", "aaa1", "", "") == str(real)
    assert agent_measure.measure(str(session / "subagents" / "agent-aaa1.jsonl")) is None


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


def _project(tmp_path: Path) -> tuple[Path, dict]:
    """An invented project with the engine at its root, naming its state folder; the
    variable unset, and no real gh or claude to reach."""
    project = tmp_path / "project"
    skip = shutil.ignore_patterns("__pycache__", "tests")
    for folder in ("scripts", "fx_engine", "hooks"):
        shutil.copytree(ENGINE / folder, project / folder, ignore=skip)
    (project / ".autonomous-team").mkdir()
    (project / ".autonomous-team" / "project.json").write_text(json.dumps(
        {"repo": "example/project", "state_dir": str(tmp_path / "named")}))
    env = _env(tmp_path)
    del env["AUTONOMOUS_TEAM_STATE_DIR"]
    stand_ins = tmp_path / "bin"
    stand_ins.mkdir()
    for name in ("gh", "claude"):
        (stand_ins / name).write_text("#!/bin/sh\nexit 1\n")
        (stand_ins / name).chmod(0o755)
    env.update(PATH=f"{stand_ins}{os.pathsep}{env['PATH']}", CLAUDE_BIN=str(stand_ins / "claude"),
               AUTONOMOUS_TEAM_REPO="example/project")
    return project, env


def _hook(script: Path, payload: dict, env: dict) -> None:
    subprocess.run(["bash", str(script)], check=True, input=json.dumps(payload), text=True,
                   env=env, timeout=120, capture_output=True)


def test_both_hooks_write_to_the_state_folder_the_project_names(tmp_path):
    project, env = _project(tmp_path)
    session = tmp_path / "claude" / "s1"
    write(session / "subagents" / "agent-aaa1.jsonl", first_stretch())
    _hook(project / "scripts" / "hooks" / "engine-agent-linked.sh",
          {"tool_name": "Agent", "tool_input": {"subagent_type": "executor"},
           "tool_response": {"agentId": "aaa1"}}, env)
    _hook(project / "scripts" / "subagent-stop-hook.sh",
          {"hook_event_name": "SubagentStop", "session_id": "s1", "agent_id": "aaa1",
           "agent_type": "executor", "transcript_path": f"{session}.jsonl",
           "last_assistant_message": "stopped early"}, env)
    store = tmp_path / "named" / "stats.duckdb"
    assert rows(store, "SELECT real_agent_id FROM agent_seen") == [("aaa1",)]
    assert rows(store, "SELECT real_agent_id, input_tok, output_tok FROM agent_run") \
        == [("aaa1", 3, 30)]
    assert not (tmp_path / "home" / ".autonomous-forever-state" / "stats.duckdb").exists()


def test_a_search_out_of_time_leaves_the_end_not_seen(tmp_path):
    env = _env(tmp_path)
    env.update(SUBAGENT_STOP_DRY_RUN="1", SUBAGENT_STOP_ARGS_FILE=str(tmp_path / "args.json"),
               SUBAGENT_STOP_REPO_ROOT_OVERRIDE=str(tmp_path / "project"),
               FX_STOP_READ_TIMEOUT_S="0.001")
    _hook(ENGINE / "scripts" / "subagent-stop-hook.sh",
          {"hook_event_name": "SubagentStop", "session_id": "s1", "agent_id": "aaa1",
           "agent_type": "executor", "transcript_path": str(tmp_path / "s1.jsonl")}, env)
    store = tmp_path / "state" / "stats.duckdb"
    assert rows(store, "SELECT real_agent_id, role FROM agent_seen") == [("aaa1", "executor")]


def test_the_linked_hook_notes_the_agent_as_started(tmp_path):
    payload = {"tool_name": "Agent", "tool_use_id": "toolu_1",
               "tool_input": {"subagent_type": "executor"}, "tool_response": {"agentId": "aaa1"}}
    done = subprocess.run(["bash", str(ENGINE / "scripts" / "hooks" / "engine-agent-linked.sh")],
                          input=json.dumps(payload), text=True, env=_env(tmp_path), timeout=60,
                          capture_output=True)
    assert (done.returncode, done.stdout) == (0, "")
    assert rows(tmp_path / "state" / "stats.duckdb",
                "SELECT real_agent_id, role FROM agent_seen") == [("aaa1", "executor")]


def age_notes(store: Path) -> None:
    for note in (store.parent / "agent-stats-pending").glob("*.settle"):
        os.utime(note, (1, 1))


def counted(store: Path, agent: str) -> list[tuple]:
    return rows(store, "SELECT total_turns, input_tok, output_tok FROM agent_run "
                       f"WHERE real_agent_id = '{agent}'")


def test_an_answer_written_after_the_stop_was_read_is_counted_later(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    assert agent_run_measured.record("stopped", "aaa1", transcript=str(path))
    assert counted(store, "aaa1") == [(2, 3, 30)]
    # Stamped before the read, in the file only afterwards.
    write(path, first_stretch() + [said(61, "a3", SONNET)])
    assert agent_run_measured.settle_pending() == 0  # too soon
    age_notes(store)
    assert agent_run_measured.settle_pending(skip="aaa1") == 0  # this very stop's own
    assert agent_run_measured.settle_pending() == 1
    assert counted(store, "aaa1") == [(3, 4, 40)]
    assert not list((store.parent / "agent-stats-pending").glob("*.settle"))


@pytest.mark.parametrize("kept", ["a later answer", "a shorter file"])
def test_reading_again_adds_nothing_stamped_later_and_takes_nothing_away(store, tmp_path, kept):
    path = write(tmp_path / "t.jsonl", first_stretch())
    assert agent_run_measured.record("stopped", "aaa1", transcript=str(path))
    later = said(0, "a3", SONNET) | {"timestamp": "2999-01-01T00:00:00Z"}
    write(path, first_stretch() + [later] if kept == "a later answer" else first_stretch()[:2])
    age_notes(store)
    assert agent_run_measured.settle_pending() == 0
    assert counted(store, "aaa1") == [(2, 3, 30)]


def test_a_second_stop_moves_the_read_time_not_the_measured_date(store, tmp_path):
    path = write(tmp_path / "t.jsonl", first_stretch())
    assert agent_run_measured.record_stopped("aaa1", str(path), "executor")
    first = rows(store, "SELECT measured_at FROM agent_run")[0][0]
    assert agent_run_measured.record_stopped("aaa1", str(path), "executor")
    again, kept = rows(store, "SELECT measured_at, first_measured_at FROM agent_run")[0]
    assert again > first and kept == first
    conn = duckdb.connect(str(store))
    try:
        assert agent_run_measured.measured_from(conn) == first
    finally:
        conn.close()


def test_the_next_stop_reads_the_earlier_one_again(store, tmp_path):
    early = write(tmp_path / "a.jsonl", first_stretch())
    other = write(tmp_path / "b.jsonl", first_stretch())
    assert agent_run_measured.main(["stopped", "--agent-id", "aaa1", "--transcript", str(early)]) == 0
    write(early, first_stretch() + [said(61, "a3", SONNET)])
    age_notes(store)
    assert agent_run_measured.main(["stopped", "--agent-id", "bbb2", "--transcript", str(other)]) == 0
    assert counted(store, "aaa1") == [(2, 3, 30)]  # the record step reads no earlier agent
    assert agent_run_measured.main(["earlier", "--skip", "bbb2"]) == 0
    assert counted(store, "aaa1") == [(3, 4, 40)]


def test_slow_earlier_work_does_not_cost_the_agent_its_row_or_id(tmp_path):
    project, env = _project(tmp_path)
    module = project / "fx_engine" / "agent_run_measured.py"
    module.write_text(module.read_text().replace(
        '        if args.command == "earlier":\n',
        '        if args.command == "earlier":\n            time.sleep(60)\n'))
    (project / "scripts" / "post-agent-hook.sh").write_text(
        '#!/bin/sh\nprintf %s "$FX_REAL_AGENT_ID" > "$TOLD"\n')
    env["TOLD"] = str(tmp_path / "told")
    session = tmp_path / "claude" / "s1"
    write(session / "subagents" / "agent-aaa1.jsonl", first_stretch())
    _hook(project / "scripts" / "subagent-stop-hook.sh",
          {"hook_event_name": "SubagentStop", "session_id": "s1", "agent_id": "aaa1",
           "agent_type": "executor", "transcript_path": f"{session}.jsonl",
           "last_assistant_message": "<!-- AGENT_OUTPUT -->\n```json\n"
           '{"agent": "executor", "verdict": "done"}\n```\n<!-- /AGENT_OUTPUT -->'}, env)
    assert rows(tmp_path / "named" / "stats.duckdb",
                "SELECT real_agent_id FROM agent_run") == [("aaa1",)]
    assert (tmp_path / "told").read_text() == "aaa1"
