"""Time to merge comes from GitHub's own two stamps."""

from __future__ import annotations

import json
import subprocess
from datetime import datetime, timezone
from pathlib import Path

import pytest

from fx_engine import stats_merge_times as m
from fx_engine import stats_reader

duckdb = pytest.importorskip("duckdb")

AT = datetime(2026, 3, 2, 12, 0, tzinfo=timezone.utc).timestamp()


def store(tmp_path, *rows):
    conn = duckdb.connect(str(tmp_path / "stats.duckdb"))
    conn.execute("CREATE TABLE metric_event (ts TIMESTAMP, metric TEXT, tags JSON, value DOUBLE, "
                 "unit TEXT, source TEXT, PRIMARY KEY(ts, metric, tags))")
    for ts, number, value in rows:
        conn.execute("INSERT INTO metric_event VALUES (CAST(? AS TIMESTAMP), ?, ?, ?, 's', 'hook')",
                     [ts, m.METRIC, json.dumps({"pr": str(number), "tag": "Bug"}), value])
    return conn


def values(conn):
    return sorted((json.loads(t)["pr"], v) for t, v in
                  conn.execute("SELECT tags, value FROM metric_event").fetchall())


def test_stored_times_are_corrected_missing_ones_added_and_a_second_run_does_nothing(tmp_path):
    conn = store(tmp_path, ("2026-03-02 12:02:00", 7, 3720.0))
    merged = {7: (AT, 3600.0), 8: (AT + 600, 50.0), 3: (AT - 90000, 9.0)}
    assert m.repair(conn, merged) == (1, 1)  # 3 was merged before anything was stored
    assert values(conn) == [("7", 3600.0), ("8", 50.0)]
    assert m.repair(conn, merged) == (0, 0)


def test_a_row_of_another_repository_with_the_same_number_is_left_alone(tmp_path):
    conn = store(tmp_path, ("2026-02-01 00:00:00", 7, 111.0))
    assert m.repair(conn, {7: (AT, 3600.0)}) == (0, 1)
    assert values(conn) == [("7", 111.0), ("7", 3600.0)]


def test_github_that_does_not_answer_gives_nothing_to_write(monkeypatch):
    def fail(*args, **kwargs):
        raise subprocess.CalledProcessError(1, "gh")

    monkeypatch.setattr(m.subprocess, "run", fail)
    assert m.github_merged("o/r") is None


def test_the_answer_is_read(monkeypatch):
    out = "7\t2026-03-02T11:00:00Z\t2026-03-02T12:00:00Z\n"
    monkeypatch.setattr(m.subprocess, "run",
                        lambda *a, **k: subprocess.CompletedProcess(a, 0, out, ""))
    assert m.github_merged("o/r") == {7: (AT, 3600.0)}


def test_a_row_the_other_repository_merged_nearer_to_is_not_overwritten(tmp_path):
    conn = store(tmp_path, ("2026-03-02 12:01:00", 7, 3720.0), ("2026-03-02 20:00:00", 7, 111.0))
    theirs = {7: (AT + 8 * 3600 - 60, 111.0)}
    assert m.repair(conn, {7: (AT, 3600.0)}, theirs) == (1, 0)
    assert values(conn) == [("7", 111.0), ("7", 3600.0)]


def test_the_other_repositorys_rows_get_its_times_and_it_gets_no_new_rows(tmp_path):
    conn = store(tmp_path, ("2026-03-02 12:01:00", 7, 9.0))
    theirs = {7: (AT, 111.0), 8: (AT, 222.0)}
    assert m.repair(conn, {}, theirs) == (1, 0)
    assert values(conn) == [("7", 111.0)]
    assert m.repair(conn, {}, theirs) == (0, 0)


def test_a_row_an_hour_early_from_the_night_the_clocks_went_back_is_corrected(tmp_path):
    merged_at = datetime(2026, 11, 1, 9, 39, 35, tzinfo=timezone.utc).timestamp()
    conn = store(tmp_path, ("2026-11-01 08:41:00", 624, 9.0))
    assert m.repair(conn, {624: (merged_at, 111.0)}) == (1, 0)
    assert values(conn) == [("624", 111.0)]


def test_a_merge_that_fits_wins_over_a_nearer_one_the_row_is_early_for(tmp_path):
    conn = store(tmp_path, ("2026-03-02 12:00:00", 7, 9.0))
    theirs = {7: (AT - 86400, 222.0)}  # a day before the row; ours 30 minutes after it
    assert m.repair(conn, {7: (AT + 1800, 111.0)}, theirs) == (1, 1)
    assert ("7", 222.0) in values(conn)


def test_odd_stored_rows_are_skipped_and_the_rest_corrected(tmp_path):
    conn = store(tmp_path, ("2026-03-02 12:01:00", 7, 9.0), ("2026-03-02 12:02:00", "²", 9.0))
    conn.execute("INSERT INTO metric_event VALUES (CAST('2026-03-02 12:03:00' AS TIMESTAMP), ?, "
                 "'[1]', 9.0, 's', 'hook')", [m.METRIC])
    assert m.repair(conn, {7: (AT, 111.0)}) == (1, 0)


def test_the_store_looked_at_is_the_one_written_and_gets_its_table(tmp_path, monkeypatch, capsys):
    from fx_engine import _repo, stats_check

    db = tmp_path / "stats.duckdb"
    duckdb.connect(str(db)).close()
    monkeypatch.setattr(_repo, "CODE_REPO", "o/code")
    monkeypatch.setattr(_repo, "DISCUSSION_REPO", "")
    monkeypatch.setattr(stats_check, "store_path", lambda: db)
    now = datetime.now(timezone.utc).timestamp()
    monkeypatch.setattr(m, "github_merged", lambda repo: {7: (now - 60, 111.0)})
    assert m.main() == 0, capsys.readouterr().err
    conn = duckdb.connect(str(db))
    assert values(conn) == [("7", 111.0)]


@pytest.mark.parametrize("discussions", ["", "o/code"])
def test_with_no_second_repository_only_the_code_one_is_asked(tmp_path, monkeypatch, discussions):
    from fx_engine import _repo, stats_check

    store(tmp_path).close()
    asked = []
    monkeypatch.setattr(_repo, "CODE_REPO", "o/code")
    monkeypatch.setattr(_repo, "DISCUSSION_REPO", discussions)
    monkeypatch.setattr(stats_check, "store_path", lambda: tmp_path / "stats.duckdb")
    monkeypatch.setattr(m, "github_merged", lambda repo: asked.append(repo) or {})
    assert m.main() == 0 and asked == ["o/code"]


def test_the_distribution_counts_a_merge_recorded_twice_once(tmp_path, monkeypatch, capsys):
    conn = store(tmp_path, ("2026-03-02 12:01:00", 7, 60.0), ("2026-03-02 12:30:00", 7, 60.0),
                 ("2026-02-01 00:00:00", 7, 90.0))
    conn.close()
    monkeypatch.setenv("STATS_DB_PATH", str(tmp_path / "stats.duckdb"))
    assert stats_reader.main(["distribution", m.METRIC]) in (0, None)
    assert json.loads(capsys.readouterr().out)["n"] == 2


@pytest.mark.parametrize("status, said", [(124, True), (137, True), (3, False), (0, False)])
def test_start_of_day_says_when_the_time_limit_cut_the_repair(status, said):
    script = (Path(m.__file__).parents[1] / "scripts" / "start-the-day.sh").read_text()
    start = script.index("MERGE_RC=0")
    block = script[start:script.index("\nfi\n", start) + 4]
    done = subprocess.run(
        ["bash", "-c", f"set -uo pipefail\nREPO_ROOT=.\ntimeout() {{ return {status}; }}\n{block}"],
        capture_output=True, text=True, timeout=30, check=True)
    assert ("stopped at the 120 s limit" in done.stdout) is said
