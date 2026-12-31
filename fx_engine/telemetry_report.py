"""fx_engine/telemetry_report.py — the opt-in daily counter report: what goes
in it, when it is due, and what became of it (D#2565).

This module reads and writes local files only and opens no connection.
``scripts/lib/telemetry.sh`` does the send, with ``curl``.

    --dry-run --json   print the report that would be sent; changes nothing
    --prepare          if a report is due, print it (stdout) and mark today done
    --record CODE      note how the send went (the server's answer on stdin)
    --stop, --switched-off, --forget-id    used by the two shell scripts

The state file (``STATE_DIR/telemetry-report.json``) holds whether a person
agreed (or later stopped), the day of the last attempt and the last result. It
never holds the install id. Nothing is sent on the config's gate alone.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

# Allow running as a script from repo root (mirrors control_plane.py).
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fx_engine import control_plane, state_paths, telemetry_install_id  # noqa: E402
from fx_engine.agent_run_tracker import _ORPHAN_ROLE  # noqa: E402

# (engine version, the date it was set). The server takes a date as the version,
# and an install carries none, so the pair lives here. A test fails when
# engine_version is bumped without moving both.
RELEASE = ("0.4.9", "2026.12.10")

WINDOW_HOURS = 24
STATE_FILENAME = "telemetry-report.json"

# Shared with fx_engine/panel_stats.py, so there is one way of counting merges.
# A PR counts when its first row was written: a later run of the post-merge hook adds another.
PRS_MERGED_SQL = (
    "SELECT count(*) FROM (SELECT min(ts) AS first FROM metric_event "
    "WHERE metric = 'time_to_merge_seconds' AND json_extract_string(tags, '$.pr') IS NOT NULL "
    "GROUP BY json_extract_string(tags, '$.pr')) WHERE first >= CAST(? AS TIMESTAMP)"
)


def os_family(platform: str = sys.platform) -> str:
    if platform.startswith("linux"):
        return "linux"
    if platform == "darwin":
        return "macos"
    if platform in ("win32", "cygwin"):
        return "windows"
    return "other"


def read_counts(now: datetime | None = None) -> dict[str, int]:
    """Counts for the last 24 hours from the stats store, read-only.

    A count with nothing behind it is left out, never sent as 0. Raises when
    the store exists but cannot be read (another process writing to it).
    """
    db = state_paths.STATS_DB
    if not db.exists():
        return {}
    import duckdb  # noqa: PLC0415

    since = (now or datetime.now(timezone.utc)) - timedelta(hours=WINDOW_HOURS)
    since_utc = since.astimezone(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    verdicts = (
        "SELECT count(*) FROM metric_event WHERE metric = 'role_verdict' "
        "AND ts >= CAST(? AS TIMESTAMP) AND json_extract_string(tags, '$.verdict') = ?"
    )
    queries = {
        "spawns": (
            "agent_run",
            "SELECT count(*) FROM agent_run WHERE epoch(start_ts) >= ? AND role <> ?",
            [since.timestamp(), _ORPHAN_ROLE],
        ),
        "prs_merged": (
            "metric_event",
            PRS_MERGED_SQL,
            [since_utc],
        ),
        "gate_pass": ("metric_event", verdicts, [since_utc, "pass"]),
        "sent_back": ("metric_event", verdicts, [since_utc, "needs-fix"]),
    }
    conn = duckdb.connect(str(db), read_only=True)
    try:
        tables = {r[0] for r in conn.execute(
            "SELECT table_name FROM information_schema.tables").fetchall()}
        counts = {}
        for name, (table, sql, args) in queries.items():
            if table in tables:
                value = conn.execute(sql, args).fetchone()[0]
                if value:
                    counts[name] = int(value)
        return counts
    finally:
        conn.close()


def build_report(install: str, counts: dict[str, int]) -> dict:
    return {
        "install": install,
        "version": RELEASE[1],
        "os": os_family(),
        "window_hours": WINDOW_HOURS,
        "counts": counts,
    }


def _state_path() -> Path:
    return state_paths.STATE_DIR / STATE_FILENAME


def read_state() -> dict:
    try:
        state = json.loads(_state_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def write_state(state: dict) -> None:
    path = _state_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.{os.getpid()}")
    tmp.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def _note(state: dict, result: str, **more) -> None:
    state["last"] = {
        "at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "result": result,
        **more,
    }
    write_state(state)


def agree() -> None:
    """Note that a person turned the report on for this install."""
    state = read_state()
    state.pop("stopped", None)
    write_state({**state, "consent": True})


def stop() -> None:
    """Withdraw it. Only opting in again, in a terminal, undoes this."""
    state = read_state()
    state.pop("consent", None)
    write_state({**state, "stopped": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")})


def switched_off() -> None:
    """The gate is off at a start of day: an agreement does not outlive that."""
    if read_state().get("consent"):
        stop()


def forget_id() -> None:
    """After a confirmed erase: a later opt-in is a new, unrelated install."""
    (state_paths.STATE_DIR / telemetry_install_id.ID_FILENAME).unlink(missing_ok=True)


def prepare(today: str | None = None) -> str | None:
    """The report to send now, as JSON, or ``None``.

    Marks the day before returning, so a send that fails is not tried again
    until tomorrow. A day with nothing to report, or a store that cannot be
    read, is not marked and gets another chance at the next start.
    """
    if not control_plane.check_gate("telemetry_report"):
        return None
    install = telemetry_install_id.read_id()
    state = read_state()
    # The config alone is never enough: it can arrive with a clone or a pull.
    if install is None or not state.get("consent") or state.get("stopped"):
        # Names no command on purpose: an agent reads this.
        print(
            "telemetry_report is on in the config, but nobody has agreed to it on this "
            "install, so nothing is sent. A person decides that in a terminal.",
            file=sys.stderr,
        )
        return None
    today = today or date.today().isoformat()
    if state.get("day") == today:
        return None
    try:
        counts = read_counts()
    except Exception:  # noqa: BLE001 -- a busy or damaged store must not stop the day
        _note(state, "skipped: the stats store could not be read")
        return None
    if not counts:
        _note(state, "nothing to report")
        return None
    state.update(day=today)
    _note(state, "sending")
    return json.dumps(build_report(install, counts))


def record(status: int, body: str) -> str | None:
    """Note how a send went. Returns a line to show when the server refused
    something, once per kind of refusal; an unreachable server says nothing.
    """
    try:
        answer = json.loads(body)
    except ValueError:
        answer = {}
    if not isinstance(answer, dict):
        answer = {}
    raw = answer.get("rejected")
    # The names come from the server: keep only what a field name looks like.
    rejected = sorted(
        {str(n) for n in raw if re.fullmatch(r"[a-z_.]{1,40}", str(n))}
    ) if isinstance(raw, list) else []
    refused = bool(raw) or status in (400, 413)

    if status == 0:
        result = "no answer from the server"
    elif status == 202 and not refused:
        result = "accepted"
    elif status == 202:
        result = "accepted, but the server dropped fields"
    else:
        result = "refused"

    state = read_state()
    signature = f"{status}:{','.join(rejected)}"
    tell = refused and state.get("told") != signature
    if refused:
        state["told"] = signature
    elif status == 202:
        state.pop("told", None)
    _note(state, result, http_status=status, rejected=rejected)

    if not tell:
        return None
    fields = f", fields: {', '.join(rejected)}" if rejected else ""
    return (
        f"telemetry_report: the server refused something in the report (HTTP {status}{fields}). "
        f"Details: {_state_path()}"
    )


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="telemetry_report")
    g = p.add_mutually_exclusive_group(required=True)
    g.add_argument("--dry-run", action="store_true", help="Print the report; change nothing.")
    g.add_argument("--prepare", action="store_true", help="Print the report if one is due.")
    g.add_argument("--record", metavar="CODE", help="Note a send; the answer on stdin.")
    g.add_argument("--stop", action="store_true", help="Stop sending.")
    g.add_argument("--switched-off", action="store_true", help="The gate was found off.")
    g.add_argument("--forget-id", action="store_true", help="Delete the id after an erase.")
    p.add_argument("--json", action="store_true", help="(--dry-run prints JSON either way)")
    args = p.parse_args(argv)

    if args.dry_run:
        # The id is never printed, so the preview shows a stand-in.
        print(json.dumps(build_report("<this install's id>", read_counts()), indent=2))
        return 0
    if args.prepare:
        report = prepare()
        if report:
            print(report)
        return 0
    if args.stop or args.switched_off or args.forget_id:
        (stop if args.stop else switched_off if args.switched_off else forget_id)()
        return 0
    status = int(args.record) if args.record.isdigit() else 0
    line = record(status, sys.stdin.read(65536))
    if line:
        print(line, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
