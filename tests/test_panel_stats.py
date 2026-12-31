"""fx_engine/panel_stats.py against an invented stats store."""
import json
import stat
import subprocess
import sys
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
duckdb = pytest.importorskip("duckdb")

from fx_engine import panel_stats, state_paths, stats_writer  # noqa: E402


@pytest.fixture()
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
    monkeypatch.delenv("STATS_DB_PATH", raising=False)
    monkeypatch.setenv("TZ", "America/Denver")
    time.tzset()
    assert state_paths.STATS_DB == tmp_path / "stats.duckdb"
    yield tmp_path
    monkeypatch.undo()
    time.tzset()


NOW = datetime(2026, 12, 30, 21, 0, tzinfo=timezone.utc)  # 14:00 local
MIDNIGHT = datetime(2026, 12, 30, 7, 0, tzinfo=timezone.utc)  # local midnight
AGO = timedelta


def store(state, metrics=()):
    """metrics: (metric, pr, value, when)."""
    conn = duckdb.connect(str(state / "stats.duckdb"))
    stats_writer._ensure_schema(conn)
    for metric, pr, value, when in metrics:
        conn.execute(
            "INSERT INTO metric_event (ts, metric, tags, value, unit) VALUES (CAST(? AS TIMESTAMP), ?, CAST(? AS JSON), ?, 'x')",
            [when.strftime("%Y-%m-%d %H:%M:%S.%f"), metric, json.dumps({"pr": str(pr)}), value])
    conn.close()


def written(state):
    assert panel_stats.write(NOW) is True
    return json.loads((state / "panel-stats.json").read_text())


def merge(pr, seconds, rounds, when):
    return [("time_to_merge_seconds", pr, seconds, when), ("fix_rounds_per_pr", pr, rounds, when)]


def test_an_empty_store_measures_nothing(state):
    store(state)
    assert written(state) == {"day": "2026-12-30", "merged": None, "merge_median_s": None,
                              "repairs": None}
    assert stat.S_IMODE((state / "panel-stats.json").stat().st_mode) == 0o600
    assert [p.name for p in state.iterdir() if p.name.startswith(".panel")] == []


def test_one_row_per_pr_and_local_midnight(state):
    second = timedelta(seconds=1)
    store(state, metrics=[
        *merge(1, 100.0, 0.0, MIDNIGHT - second),          # yesterday
        *merge(2, 300.0, 2.0, MIDNIGHT + second),          # today
        *merge(2, 9999.0, 2.0, MIDNIGHT + AGO(hours=1)),   # the hook ran again
        *merge(3, 500.0, 0.0, NOW - AGO(days=2)),
        *merge(4, 0.0, -1.0, NOW - AGO(days=2)),           # nothing measured for this one
        *merge(5, 7777.0, 5.0, NOW - AGO(days=9)),         # too old
        *merge(5, 7777.0, 5.0, NOW - AGO(hours=1)),        # and run again today: still old
    ])
    out = written(state)
    assert out["merged"] == {"today": 1, "week": 4}  # PR 5, first recorded 9 days ago, is in neither
    assert out["merge_median_s"] == 300.0
    assert out["repairs"] == {"prs": 3, "average": 0.67, "none": 2}


def test_zeros_nobody_measured_are_not_zero(state):
    store(state, metrics=[*merge(1, 0.0, 0.0, NOW - AGO(hours=1)), *merge(2, 0.0, 0.0, NOW - AGO(hours=2))])
    out = written(state)
    assert out["merge_median_s"] is None and out["repairs"] is None
    assert out["merged"] == {"today": 2, "week": 2}


def test_no_store_and_a_locked_store_write_nothing_and_keep_the_old_file(state):
    assert panel_stats.write(NOW) is False
    assert not (state / "panel-stats.json").exists()
    store(state)
    (state / "panel-stats.json").write_text("old")
    holder = subprocess.Popen(
        [sys.executable, "-c",
         "import duckdb,sys; c=duckdb.connect(sys.argv[1]); print('held', flush=True); sys.stdin.read()",
         str(state / "stats.duckdb")], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        assert holder.stdout.readline().strip() == "held"
        assert panel_stats.write(NOW) is False
        assert (state / "panel-stats.json").read_text() == "old"
    finally:
        holder.stdin.close()
        holder.wait(timeout=20)
