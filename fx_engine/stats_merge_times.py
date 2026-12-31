#!/usr/bin/env python3
"""Make "time to merge" say what GitHub says: merged minus opened.

Corrects stored rows and adds merged pull requests the post-merge hook never
saw. GitHub is asked for the whole closed list first (100 at a time); if any
page fails, nothing is changed. Running it again changes nothing more.

A stored row carries only a number, and a second repository can use the same
numbers, so a row is corrected only when it was written from five minutes
before to two days after a merge of that number, from whichever repository
merged it nearest to the row. Only when no merge fits that way may the row be
up to 65 minutes early (some rows carry a clock an hour behind).

    python3 fx_engine/stats_merge_times.py
"""

from __future__ import annotations

import json
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

_ENGINE_ROOT = str(Path(__file__).resolve().parent.parent)
if _ENGINE_ROOT not in sys.path:
    sys.path.insert(0, _ENGINE_ROOT)

METRIC = "time_to_merge_seconds"
BEFORE_S, AFTER_S = 300, 2 * 86400
EARLY_S = 65 * 60  # the last resort, for a row no merge fits within BEFORE_S
NEW_STORE_DAYS = 7  # with no row yet, how far back merged PRs are added


def github_merged(repo: str) -> dict[int, tuple[float, float]] | None:
    """{number: (merged at, seconds from opened to merged)}; None when GitHub did not answer."""
    try:
        done = subprocess.run(
            ["gh", "api", "--paginate", f"repos/{repo}/pulls?state=closed&per_page=100",
             "--jq", ".[] | select(.merged_at) | [.number, .created_at, .merged_at] | @tsv"],
            capture_output=True, text=True, timeout=300, check=True)
        found = {}
        for line in done.stdout.splitlines():
            number, opened, merged = line.split("\t")
            at = [datetime.fromisoformat(t.replace("Z", "+00:00")) for t in (opened, merged)]
            found[int(number)] = (at[1].timestamp(), (at[1] - at[0]).total_seconds())
        return found
    except (OSError, ValueError, subprocess.SubprocessError):
        return None


def repair(conn, merged: dict[int, tuple[float, float]],
           other: dict[int, tuple[float, float]] | None = None) -> tuple[int, int]:
    """(rows corrected, rows added), in one transaction.

    *other* is what a second repository merged: its rows are corrected from its
    own times, and none are added for it.
    """
    other = other or {}
    rows = conn.execute(
        "SELECT epoch(ts), CAST(ts AS VARCHAR), CAST(tags AS VARCHAR), value "
        "FROM metric_event WHERE metric = ?", [METRIC]).fetchall()
    corrected, added, have = 0, 0, set()
    floor = (min(r[0] for r in rows) - BEFORE_S if rows else
             (datetime.now(timezone.utc) - timedelta(days=NEW_STORE_DAYS)).timestamp())
    conn.execute("BEGIN TRANSACTION")
    for written, ts, tags, value in rows:
        try:
            number = str(json.loads(tags).get("pr", "")) if tags else ""
        except (ValueError, AttributeError):  # one odd row is skipped, not the repair
            continue
        if not (number.isascii() and number.isdigit()):
            continue
        # The merge of this number, in either repository, nearest to the row;
        # one the row is early for by more than BEFORE_S comes last.
        near = [(written < found[int(number)][0] - BEFORE_S,
                 abs(written - found[int(number)][0]), mine, found[int(number)][1])
                for mine, found in ((True, merged), (False, other))
                if int(number) in found
                and found[int(number)][0] - EARLY_S <= written <= found[int(number)][0] + AFTER_S]
        if not near:
            continue
        _, _, mine, seconds = min(near)
        if mine:
            have.add(int(number))
        if abs(value - seconds) >= 1:
            conn.execute(
                "UPDATE metric_event SET value = ? WHERE metric = ? "
                "AND ts = CAST(? AS TIMESTAMP) AND CAST(tags AS VARCHAR) = ?",
                [seconds, METRIC, ts, tags])
            corrected += 1
    for number, (at, seconds) in sorted(merged.items()):
        if number in have or at < floor:
            continue
        stamp = datetime.fromtimestamp(at, timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
        conn.execute(
            "INSERT OR IGNORE INTO metric_event (ts, metric, tags, value, unit, source) "
            "VALUES (CAST(? AS TIMESTAMP), ?, CAST(? AS JSON), ?, 'seconds', 'github')",
            [stamp, METRIC, json.dumps({"pr": str(number), "tag": "unknown"}), seconds])
        added += 1
    conn.execute("COMMIT")
    return corrected, added


def main() -> int:
    from fx_engine import _repo, stats_check, stats_writer  # noqa: PLC0415
    from fx_engine.stats_connection import _connect_with_retry  # noqa: PLC0415

    try:
        db = stats_check.store_path()
        if not db.exists():
            return 0
        merged = github_merged(_repo.CODE_REPO)
        other = {}
        if _repo.DISCUSSION_REPO not in ("", _repo.CODE_REPO):  # "": no second one
            other = github_merged(_repo.DISCUSSION_REPO)
        if merged is None or other is None:
            print("merge times: GitHub did not answer; nothing was changed", file=sys.stderr)
            return 3
        # The store just looked at, not whichever another default would open.
        conn = _connect_with_retry(str(db), read_only=False, retry_budget_s=15)
        try:
            stats_writer._ensure_schema(conn)  # a store with no rows yet has no table
            corrected, added = repair(conn, merged, other)
        finally:
            conn.close()
    except Exception as exc:  # noqa: BLE001 - said in a sentence, not a traceback
        print(f"merge times: not corrected ({type(exc).__name__}: {exc})", file=sys.stderr)
        return 3
    if corrected or added:
        print(f"merge times: {corrected} corrected, {added} added from GitHub")
    return 0


if __name__ == "__main__":
    sys.exit(main())
