"""stats check: each number is right, wrong for some, or not measured."""

from __future__ import annotations

import json
import time
from datetime import datetime, timezone
from pathlib import Path

import duckdb
import pytest

from fx_engine import agent_run_measured, agent_run_tracker, stats_check
from fx_engine.tests.transcripts import write

SONNET, OPUS = "model-a", "model-b"


def stamp(seconds_ago: float) -> str:
    return datetime.fromtimestamp(time.time() - seconds_ago, timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%S.%fZ")


def transcript(start_ago: float, model: str = SONNET) -> list[dict]:
    usage = {"input_tokens": 1, "output_tokens": 10, "cache_read_input_tokens": 100,
             "cache_creation_input_tokens": 5}
    return [{"type": "user", "timestamp": stamp(start_ago)},
            {"type": "assistant", "timestamp": stamp(start_ago - 100),
             "message": {"id": "a1", "model": model, "usage": usage}}]


@pytest.fixture
def project(tmp_path, monkeypatch):
    db = tmp_path / "stats.duckdb"
    monkeypatch.setattr(agent_run_tracker, "_db_path", lambda: db)
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
    folder = tmp_path / "transcripts"
    merged = tmp_path / "merged.json"
    merged.write_text("[]")

    def agent(name: str, start_ago: float = 1000, model: str = SONNET) -> Path:
        return write(folder / "s1" / "subagents" / f"agent-{name}.jsonl",
                     transcript(start_ago, model))

    def check(capsys, *extra: str) -> tuple[int, dict]:
        code = stats_check.main(["--json", "--transcripts", str(folder),
                                 "--merged-prs", str(merged), *extra])
        report = json.loads(capsys.readouterr().out)
        return code, {line["number"]: line["result"] for line in report["numbers"]}

    return db, agent, check, merged


def record(name: str, path: Path) -> None:
    assert agent_run_measured.record_stopped(name, str(path), "executor")


def test_a_measured_store_is_right(project, capsys):
    _, agent, check, _ = project
    record("aaa1", agent("aaa1"))
    record("bbb2", agent("bbb2", model=OPUS))
    code, got = check(capsys)
    assert code == 0
    for number in ("agents with their own row", "start time", "end time", "duration",
                   "active time", "model"):
        assert got[number] == "right", number
    for number in ("input tokens", "output tokens", "cache read tokens", "cache write tokens",
                   "answers (turns)"):
        assert got[number] == "right", number


def test_one_wrong_finished_agent_does_not_drown_among_running_ones(project, capsys):
    db, agent, check, _ = project
    paths = {name: agent(name) for name in ("done1", "done2", "run1", "run2")}
    for name, path in paths.items():
        record(name, path)
    later = {"type": "assistant", "timestamp": stamp(-30),
             "message": {"id": "a2", "model": SONNET, "usage": {"output_tokens": 5000}}}
    for name in ("run1", "run2"):  # still at work: their transcripts grew
        write(paths[name], transcript(1000) + [later])
    assert check(capsys)[0] == 0
    conn = duckdb.connect(str(db))
    conn.execute("UPDATE agent_run SET output_tok = output_tok + 1000 "
                 "WHERE real_agent_id = 'done2'")
    conn.close()
    code, got = check(capsys)
    assert code == 1
    assert got["output tokens"] == "wrong for 1 of 4"
    assert got["input tokens"] == got["end time"] == "right"
    stats_check.main(["--transcripts", str(db.parent / "transcripts"),
                      "--merged-prs", str(db.parent / "merged.json")])
    said = capsys.readouterr().out
    assert "(done2 stored 1010, really 10; 2 grew since, compared up to when recorded)" in said


def test_wrong_tokens_model_and_times_are_named(project, capsys):
    db, agent, check, _ = project
    record("aaa1", agent("aaa1"))
    conn = duckdb.connect(str(db))
    conn.execute("UPDATE agent_run SET output_tok = 15, model = 'other', duration_s = 0")
    conn.close()
    code, got = check(capsys)
    assert code == 1
    assert got["output tokens"] == got["model"] == got["duration"] == "wrong for 1 of 1"
    assert got["input tokens"] == "right"


def test_a_missing_row_counts_only_after_measuring_began(project, capsys):
    _, agent, check, _ = project
    agent("old1", start_ago=5000)  # ran before anything was measured
    db = project[0]
    record("aaa1", agent("aaa1"))
    conn = duckdb.connect(str(db))  # measuring began 70 minutes ago, after old1 ended
    conn.execute("UPDATE agent_run SET first_measured_at = now() - INTERVAL 70 MINUTE")
    conn.close()
    write(agent("new1"), transcript(3600))  # ran afterwards and was never recorded
    write(agent("run1"), transcript(100))  # no start note, wrote just now: still at work
    code, got = check(capsys)
    assert code == 1
    assert got["agents with their own row"] == "wrong for 1 of 2"
    assert got["agents from before measuring"] == "not measured"


def test_an_agent_with_no_stop_and_one_still_running_are_not_called_wrong(project, capsys):
    _, agent, check, _ = project
    path = agent("aaa1")
    record("aaa1", path)
    write(path, transcript(1000) + [{"type": "user", "timestamp": stamp(-10)}])  # resumed
    agent_run_measured.record_seen("bbb2", "executor")
    time.sleep(0.05)
    write(agent("bbb2"), transcript(-10))
    code, got = check(capsys)
    assert code == 0
    assert got["agents with no stop reported"] == "not measured"
    assert got["output tokens"] == got["end time"] == "right"  # up to when it was recorded


def test_an_empty_store_measures_nothing(project, capsys):
    db, agent, check, _ = project
    agent("aaa1")
    agent_run_tracker.complete_run("old-row", verdict="pass", role="executor")
    code, got = check(capsys)
    assert code == 0
    assert got["agents with their own row"] == got["output tokens"] == "not measured"
    assert got["rows tied to no agent"] == "not measured"


def test_merged_pull_requests_and_their_times(project, capsys):
    db, _, check, merged = project
    agent_run_measured.record_seen("aaa1")
    conn = duckdb.connect(str(db))
    conn.execute("CREATE TABLE metric_event (ts TIMESTAMP, metric VARCHAR, tags VARCHAR, "
                 "value DOUBLE)")
    for number, seconds in ((1, 3600.0), (2, 9999.0)):
        conn.execute("INSERT INTO metric_event VALUES (now(), 'time_to_merge_seconds', ?, ?)",
                     [json.dumps({"pr": str(number)}), seconds])
    conn.close()
    done = datetime.now(timezone.utc).replace(microsecond=0)
    opened = datetime.fromtimestamp(done.timestamp() - 3600, timezone.utc)
    merged.write_text(json.dumps([{"number": n, "createdAt": opened.isoformat(),
                                   "mergedAt": done.isoformat()} for n in (1, 2, 3)]))
    code, got = check(capsys)
    assert code == 1
    assert got["pull requests merged"] == "wrong for 1 of 3"
    assert got["time to merge"] == "wrong for 1 of 2"


def test_github_that_cannot_be_read_is_not_measured(project, capsys):
    db, _, check, merged = project
    agent_run_measured.record_seen("aaa1")
    merged.write_text("not json")
    code, got = check(capsys)
    assert (code, got["pull requests merged"]) == (0, "not measured")


def test_started_never_stopped_and_unwritten_runs_are_shown(project, capsys):
    db, _, check, _ = project
    agent_run_measured.record_seen("gone1", "executor")  # no transcript, no stop
    note = db.parent / "agent-stats-pending" / "stopped-held1.json"
    note.parent.mkdir()
    note.write_text("{}")
    (note.parent / "stopped-lost1.dropped").write_text("{}")
    stats_check.main(["--transcripts", "nowhere", "--merged-prs", str(db.parent / "merged.json")])
    out = capsys.readouterr().out
    assert "agents with no stop reported   not measured  (1: started, end not seen" in out
    assert "runs waiting to be written     not measured  (1:" in out
    assert "runs given up                  not measured  (1:" in out


def test_without_the_variable_the_projects_named_folder_is_read(tmp_path, monkeypatch):
    from fx_engine import state_dir_config

    default = Path.home() / ".autonomous-forever-state" / "stats.duckdb"
    monkeypatch.setattr(agent_run_tracker, "_db_path", lambda: default)
    monkeypatch.setattr(state_dir_config, "configured", lambda: tmp_path / "named")
    assert stats_check.store_path() == tmp_path / "named" / "stats.duckdb"


def test_no_store_says_so(project, capsys):
    assert stats_check.main(["--transcripts", "nowhere"]) == 2
    assert "not measured" in capsys.readouterr().err


def test_a_resumed_agent_is_compared_up_to_its_last_stop(project, capsys):
    _, agent, check, _ = project
    path = agent("aaa1")
    record("aaa1", path)
    later = transcript(0)[1]
    later["message"]["id"] = "a2"
    later["timestamp"] = stamp(0)
    with path.open("a") as handle:
        handle.write(json.dumps(later) + "\n")
    record("aaa1", path)
    code, got = check(capsys)
    assert code == 0
    assert got["answers (turns)"] == got["output tokens"] == got["end time"] == "right"


def resumed_after_recording(project, first_column: str) -> None:
    """A store as the earlier recorder left it: counts of a later stop, the time
    of the first one, and no first_measured_at."""
    db, agent, _, _ = project
    path = agent("aaa1")
    record("aaa1", path)
    conn = duckdb.connect(str(db))
    conn.execute("UPDATE agent_run SET measured_at = to_timestamp(?), first_measured_at = NULL",
                 [time.time() - 950])
    if first_column == "absent":
        conn.execute("CREATE TABLE old AS SELECT * EXCLUDE (first_measured_at) FROM agent_run")
        conn.execute("DROP TABLE agent_run")
        conn.execute("ALTER TABLE old RENAME TO agent_run")
    conn.close()


@pytest.mark.parametrize("first_column", ["absent", "empty"])
def test_a_row_from_the_earlier_recorder_is_not_called_wrong_or_right(project, capsys, first_column):
    _, agent, check, _ = project
    resumed_after_recording(project, first_column)
    code, said = check(capsys)
    assert code == 0
    assert said["output tokens"] == said["end time"] == "not measured"
    assert said["rows from an earlier version"] == "not measured"


def test_a_row_with_no_transcript_left_is_said_not_to_be_checked(project, capsys):
    _, agent, check, merged = project
    record("aaa1", agent("aaa1"))
    gone = agent("bbb2")
    record("bbb2", gone)
    gone.unlink()
    check(capsys)
    stats_check.main(["--transcripts", str(gone.parents[2]), "--merged-prs", str(merged)])
    out = capsys.readouterr().out
    assert "1 of 1; 1 more not checked" in out and "1: gone or unreadable" in out


@pytest.mark.parametrize("line", [
    '{"timestamp": "%s", "message": {"id": ["a"], "usage": {"output_tokens": 9}}}',
    '{"timestamp": "%s", "x": ' + '[' * 100000 + ']' * 100000 + '}',
])
def test_a_line_that_cannot_be_read_is_skipped_counted_and_named(project, capsys, line):
    _, agent, check, _ = project
    path = agent("aaa1")
    record("aaa1", path)
    with path.open("a") as handle:
        handle.write(line.replace("%s", stamp(900)) + "\n")
    code, said = check(capsys)
    assert code == 0 and said["output tokens"] == "right"
    assert said["transcript lines skipped"] == "not measured"


@pytest.mark.parametrize("trouble", ["no duckdb", "held", "a bug"])
def test_a_check_that_cannot_run_is_not_a_wrong_number(project, capsys, monkeypatch, trouble):
    _, agent, _, merged = project
    record("aaa1", agent("aaa1"))
    if trouble == "no duckdb":
        monkeypatch.setitem(__import__("sys").modules, "duckdb", None)
    else:
        kind = duckdb.IOException if trouble == "held" else KeyError

        def fail(*args, **kwargs):
            raise kind("boom")

        monkeypatch.setattr(stats_check, "read_store", fail)
    assert stats_check.main(["--merged-prs", str(merged)]) == 3
    err = capsys.readouterr().err
    assert err.startswith("not measured: ") and len(err.strip().splitlines()) == 1
