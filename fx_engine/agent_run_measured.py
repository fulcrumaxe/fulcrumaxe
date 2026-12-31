#!/usr/bin/env python3
"""One agent_run row per real agent, measured from its own transcript.

A row is found by the agent's real id, so an agent that is resumed updates its
row instead of adding one: every stop recounts the whole transcript. Rows
written before this carry no measured_at; measured_from() is the date from
which the numbers are measured ones. Rows are never deleted.

measured_at is when the row's counts were read. A transcript is written while
the agent works, and its last answer may reach the file after the stop hook read
it, so a later stop reads it once more, up to that same moment.

An agent that was started and never reported a stop is in agent_seen with no
measured row: its end was not seen. It is kept out of agent_run on purpose, as
open rows there count against the spawn limits.

CLI:
  agent_run_measured.py stopped --agent-id ID --transcript PATH [--role R]
                                [--event-id E] [--discussion N] [--pr N]
  agent_run_measured.py earlier [--skip ID]
  agent_run_measured.py seen    < PostToolUse(Agent) payload on stdin
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import re
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

_ENGINE_ROOT = str(Path(__file__).resolve().parent.parent)
if _ENGINE_ROOT not in sys.path:
    sys.path.insert(0, _ENGINE_ROOT)

from fx_engine import agent_measure, agent_run_tracker  # noqa: E402

logger = logging.getLogger(__name__)

_AGENT_ID = re.compile(r"[A-Za-z0-9_-]{1,64}")
MAX_TRIES = 5  # of a write that did not fail because the store was held
_ROLE = re.compile(r"[a-z][a-z-]{0,40}")
_NEW_COLUMNS = {"real_agent_id": "VARCHAR", "active_s": "DOUBLE",
                "model_usage": "VARCHAR", "measured_at": "TIMESTAMPTZ",
                "first_measured_at": "TIMESTAMPTZ", "review_pr": "INTEGER",
                "review_head": "VARCHAR", "review_verdict": "VARCHAR"}
_COUNTS = ("start_ts = ?, end_ts = ?, duration_s = ?, active_s = ?, total_turns = ?, "
           "model = ?, model_usage = ?, input_tok = ?, output_tok = ?, cache_read = ?, "
           "cache_write = ?, cache_creation_tokens = ?, review_pr = ?, review_head = ?, "
           "review_verdict = ?")
SETTLE_AFTER_S = 60  # by then what was stamped before the read is in the file
# A long agent passes 2^31 cache-read tokens.
_WIDE_COLUMNS = ("input_tok", "output_tok", "cache_read", "cache_write", "cache_creation_tokens")
_LOCK_TRIES, _LOCK_WAIT_S = 30, 0.2


def role_name(raw) -> str:
    """"plugin:executor" -> "executor"; "unknown" for anything not a role name."""
    name = str(raw or "").rsplit(":", 1)[-1].strip().lower()
    return name if _ROLE.fullmatch(name) else "unknown"


def _connect():
    """The stats store. Several agents can stop at once, so wait for the lock."""
    import duckdb  # noqa: PLC0415

    path = agent_run_tracker._db_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    for left in range(_LOCK_TRIES, 0, -1):
        try:
            return duckdb.connect(str(path))
        except duckdb.IOException:
            if left == 1:
                raise
            time.sleep(_LOCK_WAIT_S)


def ensure_schema(conn) -> None:
    """agent_run with the measured columns and wide token counts, and agent_seen."""
    agent_run_tracker._ensure_schema(conn)
    types = dict(conn.execute(
        "SELECT column_name, data_type FROM information_schema.columns "
        "WHERE table_name = 'agent_run'").fetchall())
    for column, kind in _NEW_COLUMNS.items():
        if column not in types:
            conn.execute(f"ALTER TABLE agent_run ADD COLUMN {column} {kind}")
    narrow = [c for c in _WIDE_COLUMNS if types.get(c) == "INTEGER"]
    if narrow:
        # DuckDB refuses to change a column of a table that has indexes.
        conn.execute("DROP INDEX IF EXISTS idx_agent_run_role_start")
        conn.execute("DROP INDEX IF EXISTS idx_agent_run_pr")
        for column in narrow:
            conn.execute(f"ALTER TABLE agent_run ALTER COLUMN {column} SET DATA TYPE BIGINT")
        agent_run_tracker._ensure_schema(conn)
    conn.execute("CREATE TABLE IF NOT EXISTS agent_seen "
                 "(real_agent_id VARCHAR PRIMARY KEY, role VARCHAR, seen_at TIMESTAMPTZ)")


def _row_for(conn, agent_id: str, event_id: str | None) -> tuple[str, bool]:
    """(agent_run key for this agent, whether that row exists already)."""
    found = conn.execute("SELECT agent_id FROM agent_run WHERE real_agent_id = ?",
                         [agent_id]).fetchone()
    if found:
        return found[0], True
    if event_id:
        row = conn.execute("SELECT end_ts, real_agent_id FROM agent_run WHERE agent_id = ?",
                           [event_id]).fetchone()
        if row is None:
            return event_id, False
        if row == (None, None):  # the open row the spawn wrapper started
            return event_id, True
    return agent_id, False


def _issue_number(value) -> int | None:
    """A Discussion or PR number the column can hold, else None."""
    return value if isinstance(value, int) and 0 < value < 2**31 else None


def _counts(measured: dict) -> list:
    """The values of _COUNTS."""
    return [datetime.fromtimestamp(measured["start"], timezone.utc),
            datetime.fromtimestamp(measured["end"], timezone.utc),
            measured["end"] - measured["start"], measured["active_s"], measured["answers"],
            measured["model"], json.dumps(measured["models"], sort_keys=True),
            measured["input"], measured["output"], measured["cache_read"],
            measured["cache_write"], measured["cache_write"],
            *(measured["review"][key] for key in ("pr", "head", "verdict"))]


def record_stopped(agent_id: str, transcript: str, role: str = "", event_id: str | None = None,
                   discussion: int | None = None, pr: int | None = None) -> bool:
    """Write what the transcript says about this agent. False when nothing was written."""
    if not _AGENT_ID.fullmatch(agent_id or ""):
        return False
    measured_at = datetime.now(timezone.utc)  # before reading: what follows is not in it
    measured = agent_measure.measure(transcript, role=role_name(role)) if transcript else None
    if measured is None:
        return False
    if measured["bad_lines"]:
        logger.warning("agent_run_measured: %s: skipped lines %s of %s", agent_id,
                       measured["bad_lines"][:5], transcript)
    start = datetime.fromtimestamp(measured["start"], timezone.utc)
    role = role_name(role)
    discussion, pr = _issue_number(discussion), _issue_number(pr)
    conn = _connect()
    try:
        ensure_schema(conn)
        conn.execute("BEGIN TRANSACTION")  # both writes or neither; closing undoes it
        key, exists = _row_for(conn, agent_id, event_id)
        if not exists:
            conn.execute("INSERT INTO agent_run (agent_id, role, start_ts, event_id) "
                         "VALUES (?, ?, ?, ?)", [key, role, start, key])
        conn.execute(
            f"UPDATE agent_run SET real_agent_id = ?, {_COUNTS}, "
            "discussion = COALESCE(discussion, ?), pr = COALESCE(pr, ?), "
            "end_source = 'observed', "
            "first_measured_at = COALESCE(first_measured_at, measured_at, ?), measured_at = ? "
            "WHERE agent_id = ?",
            [agent_id, *_counts(measured), discussion, pr, measured_at, measured_at, key])
        conn.execute("COMMIT")
    finally:
        conn.close()
    return True


def _pending_dir() -> Path:
    return Path(agent_run_tracker._db_path()).parent / "agent-stats-pending"


def record(kind: str, agent_id: str, **what) -> bool:
    """record_stopped or record_seen, with a note on disk until it has happened.

    A store held by another writer, a crash or a kill at the time limit leaves
    the note; the next stop that writes does it then.
    """
    if not _AGENT_ID.fullmatch(agent_id or ""):
        return False
    note = _pending_dir() / f"{kind}-{agent_id}.json"
    told = {"kind": kind, "agent_id": agent_id, **what}
    _write_note(note, told)
    done = _WRITERS[kind](agent_id, **what)
    if done:
        note.unlink(missing_ok=True)
        if kind == "stopped":
            _write_note(_pending_dir() / f"{agent_id}.settle",
                        {"transcript": what["transcript"]})
    else:
        _count_try(note, told)
    return done


def _write_note(note: Path, told: dict) -> None:
    """Whole or not at all, and for this user only."""
    note.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(note.parent, 0o700)
    fd, temporary = tempfile.mkstemp(dir=note.parent, suffix=".tmp")  # mode 600
    with os.fdopen(fd, "w") as handle:
        json.dump(told, handle)
    os.replace(temporary, note)


def _count_try(note: Path, told: dict) -> None:
    """One more try that cannot have worked; after MAX_TRIES the note is dropped."""
    told["tries"] = int(told.get("tries", 0)) + 1
    _write_note(note, told)
    if told["tries"] >= MAX_TRIES:
        note.replace(note.with_suffix(".dropped"))


def pending(folder: Path | None = None) -> list[Path]:
    """Notes of writes that have not happened yet, longest waiting first."""
    def age(path: Path) -> float:
        try:
            return path.stat().st_mtime
        except OSError:
            return 0.0

    return sorted((folder or _pending_dir()).glob("*.json"), key=age)


def _to_back(note: Path) -> None:
    try:
        os.utime(note)
    except OSError:  # gone or not ours: the read that follows says so
        pass


def recount_pending(limit: int = 3) -> int:
    """Do up to *limit* of the writes that did not happen. Returns how many did."""
    import duckdb  # noqa: PLC0415

    done = 0
    for note in pending()[:limit]:
        try:
            with agent_measure._regular_file(str(note)) as handle:  # no links, no pipes
                told = json.loads(handle.read(1 << 16))
            what = dict(told)
            writer, agent_id = _WRITERS[what.pop("kind")], what.pop("agent_id")
            what.pop("tries", None)
        except (OSError, ValueError, KeyError, TypeError):
            note.unlink(missing_ok=True)  # not a note
            continue
        _to_back(note)  # first: a run cut off at the time limit must not be first again
        try:
            written = writer(agent_id, **what)
        except duckdb.IOException as exc:  # the store is held: not the note's fault
            logger.warning("agent_run_measured: %s still not written: %s", note.stem, exc)
        except Exception as exc:  # noqa: BLE001
            logger.warning("agent_run_measured: %s not written: %s", note.stem, exc)
            _count_try(note, told)
        else:
            if written:
                note.unlink(missing_ok=True)
                done += 1
            else:
                _count_try(note, told)
    return done


def settle_pending(skip: str = "", limit: int = 3) -> int:
    """Read again the transcripts of earlier stops. Returns how many rows grew.

    Only answers stamped up to the row's measured_at are counted, and a row is
    never made smaller.
    """
    import duckdb  # noqa: PLC0415

    aged = []
    for note in _pending_dir().glob("*.settle"):
        try:
            written = note.stat().st_mtime
        except OSError:
            continue
        if note.stem != skip and time.time() - written >= SETTLE_AFTER_S:
            aged.append((written, note))
    grew = 0
    for _, note in sorted(aged)[:limit]:
        _to_back(note)
        try:
            with agent_measure._regular_file(str(note)) as handle:
                transcript = json.loads(handle.read(1 << 16))["transcript"]
            grew += _settle(note.stem, str(transcript))
        except duckdb.IOException as exc:  # the store is held: try again later
            logger.warning("agent_run_measured: %s not read again: %s", note.stem, exc)
            continue
        except Exception as exc:  # noqa: BLE001 - the row stays as first read
            logger.warning("agent_run_measured: %s not read again: %s", note.stem, exc)
        note.unlink(missing_ok=True)
    return grew


def _settle(agent_id: str, transcript: str) -> bool:
    conn = _connect()
    try:
        ensure_schema(conn)
        row = conn.execute(
            "SELECT epoch(measured_at), total_turns, output_tok, role FROM agent_run "
            "WHERE real_agent_id = ?", [agent_id]).fetchone()
        if row is None or row[0] is None:
            return False
        measured = agent_measure.measure(transcript, until=row[0], role=role_name(row[3]))
        if measured is None:
            return False
        now, before = (measured["answers"], measured["output"]), (row[1] or 0, row[2] or 0)
        if now == before or now[0] < before[0] or now[1] < before[1]:
            return False
        conn.execute(f"UPDATE agent_run SET {_COUNTS} WHERE real_agent_id = ?",
                     [*_counts(measured), agent_id])
        return True
    finally:
        conn.close()


def record_seen(agent_id: str, role: str = "") -> bool:
    """Note that an agent with this id was started."""
    if not _AGENT_ID.fullmatch(agent_id or ""):
        return False
    conn = _connect()
    try:
        ensure_schema(conn)
        conn.execute("INSERT OR IGNORE INTO agent_seen VALUES (?, ?, ?)",
                     [agent_id, role_name(role), datetime.now(timezone.utc)])
    finally:
        conn.close()
    return True


def end_not_seen(conn) -> list[tuple[str, str, datetime]]:
    """(id, role, seen at) of started agents that have reported no stop."""
    return conn.execute(
        "SELECT s.real_agent_id, s.role, s.seen_at FROM agent_seen s "
        "WHERE NOT EXISTS (SELECT 1 FROM agent_run r WHERE r.real_agent_id = s.real_agent_id) "
        "ORDER BY s.seen_at").fetchall()


def measured_from(conn) -> datetime | None:
    """When the first measured row was written; older rows are not comparable."""
    return conn.execute(
        "SELECT min(COALESCE(first_measured_at, measured_at)) FROM agent_run").fetchone()[0]


_WRITERS = {"stopped": record_stopped, "seen": record_seen}


def _seen_from_payload(payload) -> bool:
    if not isinstance(payload, dict) or payload.get("tool_name") not in ("Agent", "Task"):
        return False
    response, given = payload.get("tool_response"), payload.get("tool_input")
    response = response if isinstance(response, dict) else {}
    given = given if isinstance(given, dict) else {}
    agent_id = response.get("agentId") or response.get("agent_id")
    return isinstance(agent_id, str) and record("seen", agent_id,
                                                role=str(given.get("subagent_type") or ""))


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(level=logging.WARNING, stream=sys.stderr)
    parser = argparse.ArgumentParser(description="Record what an agent really did")
    sub = parser.add_subparsers(dest="command", required=True)
    stopped = sub.add_parser("stopped")
    stopped.add_argument("--agent-id", required=True)
    stopped.add_argument("--transcript", required=True)
    stopped.add_argument("--role", default="", help="used when stdin names no agent_type")
    stopped.add_argument("--payload-stdin", action="store_true",
                         help="read the stop payload's agent_type (plugin roles keep their name)")
    stopped.add_argument("--event-id", default="")
    stopped.add_argument("--discussion", default="")
    stopped.add_argument("--pr", default="")
    seen = sub.add_parser("seen")
    seen.add_argument("--agent-id", default="", help="else the payload's tool_response names it")
    earlier = sub.add_parser("earlier", help="writes and re-reads left from earlier stops")
    earlier.add_argument("--skip", default="", help="the agent that is stopping now")
    args = parser.parse_args(argv)
    try:
        if args.command == "earlier":
            recount_pending()
            settle_pending(skip=args.skip)
        elif args.command == "seen" and args.agent_id:
            record("seen", args.agent_id,
                   role=str(json.load(sys.stdin).get("agent_type") or ""))
        elif args.command == "seen":
            _seen_from_payload(json.load(sys.stdin))
        else:
            role = args.role
            if args.payload_stdin:
                given = json.load(sys.stdin).get("agent_type")
                role = given if isinstance(given, str) and given else role
            discussion, pr = (int(n) if n.isdigit() else None
                              for n in (args.discussion, args.pr))
            written = record("stopped", args.agent_id, transcript=args.transcript, role=role,
                             event_id=args.event_id or None, discussion=discussion, pr=pr)
            if not written:
                return 1
    except Exception as exc:  # noqa: BLE001 - a hook step: say it, never stop the agent
        logger.warning("agent_run_measured %s failed: %s", args.command, exc)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
