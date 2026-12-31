"""fx_engine/panel_stats.py — the few statistics the engine panel shows.

The panel cannot read the stats store, so after a merge and at a loop tick the
engine writes them to one small file, ``STATE_DIR/panel-stats.json`` (mode 600,
replaced whole). One query per number; to add one, add its query to ``compute`` and
its line to ``STAT_LINES`` in hooks/engine-panel/panel.mjs. A number nobody measured is ``null``,
never 0. Nothing is written when the store is missing, locked or unreadable, or
duckdb is not installed: the last file stays, and the panel shows its age.

    python3 fx_engine/panel_stats.py     # always exits 0
"""
from __future__ import annotations

import json
import os
import sys
import tempfile
import threading
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

# Allow running as a script from repo root (mirrors control_plane.py).
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fx_engine import state_paths  # noqa: E402
from fx_engine.stats_connection import _connect_with_retry  # noqa: E402
from fx_engine.telemetry_report import PRS_MERGED_SQL  # noqa: E402

FILENAME = "panel-stats.json"
TIME_LIMIT_S = 10.0
LOCK_RETRY_S = 1.0

# One row per PR, the first recorded: a repeated post-merge run adds later rows.
_FIRST_PER_PR = (
    "SELECT arg_min(value, ts) AS value, min(ts) AS first FROM metric_event "
    "WHERE metric = '{}' GROUP BY json_extract_string(tags, '$.pr')"
)
MEDIAN_SQL = (
    "SELECT median(value) FROM (" + _FIRST_PER_PR.format("time_to_merge_seconds") + ") "
    "WHERE first >= CAST(? AS TIMESTAMP) AND value > 0"  # 0: the opening time was not known
)
# -1 is the hook's own "could not count". The last column says whether counting ever found one.
REPAIRS_SQL = (
    "SELECT count(*), avg(value), count(*) FILTER (WHERE value = 0), "
    "(SELECT count(*) FROM metric_event WHERE metric = 'fix_rounds_per_pr' AND value > 0) "
    "FROM (" + _FIRST_PER_PR.format("fix_rounds_per_pr") + ") "
    "WHERE first >= CAST(? AS TIMESTAMP) AND value >= 0"
)


def _day_start(day: date) -> datetime:
    """Local midnight, with that day's own offset from UTC."""
    return datetime(day.year, day.month, day.day).astimezone()


def _utc_text(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")


def compute(conn, now: datetime) -> dict:
    """The numbers for *now*'s local day, and for it with the six days before."""
    today = now.astimezone().date()
    day, week = _day_start(today), _day_start(today - timedelta(days=6))
    tables = {r[0] for r in conn.execute("SELECT table_name FROM information_schema.tables").fetchall()}
    out: dict = {"day": today.isoformat(), "merged": None, "merge_median_s": None, "repairs": None}
    if "metric_event" in tables:
        in_week = conn.execute(PRS_MERGED_SQL, [_utc_text(week)]).fetchone()[0]
        if in_week:
            in_day = conn.execute(PRS_MERGED_SQL, [_utc_text(day)]).fetchone()[0]
            out["merged"] = {"today": in_day, "week": in_week}
        out["merge_median_s"] = conn.execute(MEDIAN_SQL, [_utc_text(week)]).fetchone()[0]
        prs, average, none, ever = conn.execute(REPAIRS_SQL, [_utc_text(week)]).fetchone()
        if prs and ever:
            out["repairs"] = {"prs": prs, "average": round(average, 2), "none": none}
    return out


def _replace(path: Path, data: dict) -> None:
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".panel-stats-")  # mode 600
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def write(now: datetime | None = None) -> bool:
    """Write the file. False, and the old file kept, when the store cannot be read."""
    try:
        db = state_paths.STATS_DB
        if not db.exists():
            return False
        conn = _connect_with_retry(str(db), read_only=True, retry_budget_s=LOCK_RETRY_S)
        timer = threading.Timer(TIME_LIMIT_S, conn.interrupt)
        timer.daemon = True
        timer.start()
        try:
            data = compute(conn, now or datetime.now(timezone.utc))
        finally:
            timer.cancel()
            conn.close()
        _replace(state_paths.STATE_DIR / FILENAME, data)
        return True
    except Exception as exc:  # noqa: BLE001 -- a statistic never stops a merge or the loop
        print(f"panel-stats: not written ({exc.__class__.__name__})", file=sys.stderr)
        return False


if __name__ == "__main__":
    write()
