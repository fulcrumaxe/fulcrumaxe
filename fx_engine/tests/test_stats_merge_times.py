"""Time to merge comes from GitHub's own two stamps."""

from __future__ import annotations

import json
import subprocess
from datetime import datetime, timezone

import pytest

from fx_engine import stats_merge_times as m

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
