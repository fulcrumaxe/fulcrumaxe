#!/usr/bin/env python3
"""Is what the stats store says true?

Compares the store with the agents' own transcripts and with the pull requests
GitHub says were merged, over the last N days, and says for each number:
right, wrong for how many and which, or not measured. Agents are compared one
by one, one whose transcript grew since up to the moment it was recorded. It
reads; it writes nothing.

    python3 fx_engine/stats_check.py [--days 7] [--json]
                                     [--transcripts DIR] [--merged-prs FILE]

Exit status: 0 when no number is wrong, 1 when one is, 2 when there is no store,
3 when the check could not be done (no duckdb, the store held, an error).
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

_ENGINE_ROOT = str(Path(__file__).resolve().parent.parent)
if _ENGINE_ROOT not in sys.path:
    sys.path.insert(0, _ENGINE_ROOT)

from fx_engine import agent_measure, agent_run_measured, agent_run_tracker  # noqa: E402

TOLERANCE = 0.02  # for times; counts must match exactly
NAMED = 5         # mismatches named on a line


def transcripts_dir() -> Path:
    """Where Claude Code files this project's transcripts."""
    from fx_engine import project_paths, state_owner  # noqa: PLC0415

    root = state_owner.main_checkout(str(project_paths.install_root()))
    name = re.sub(r"[^A-Za-z0-9]", "-", root)
    return Path.home() / ".claude" / "projects" / name


def store_path() -> Path:
    """The store the hooks write: the project's own state folder, also from a
    shell that has no AUTONOMOUS_TEAM_STATE_DIR."""
    db = Path(agent_run_tracker._db_path())
    if db == Path.home() / ".autonomous-forever-state" / "stats.duckdb":  # nothing chose one
        from fx_engine import state_dir_config  # noqa: PLC0415

        named = state_dir_config.usable(state_dir_config.configured())
        if named:
            return named / "stats.duckdb"
    return db


def read_truth(folder: Path, since: float) -> dict[str, dict]:
    """Every agent with a transcript line since *since*, measured."""
    found = {}
    for path in Path(folder).glob("**/subagents/**/agent-*.jsonl"):
        try:
            if path.stat().st_mtime < since:
                continue
        except OSError:
            continue
        measured = agent_measure.measure(str(path))
        if measured and measured["end"] >= since:
            found[path.stem[len("agent-"):]] = {**measured, "path": str(path)}
    return found


def read_store(db: Path, since: datetime) -> dict:
    """What the store says. A column or table it lacks reads as nothing."""
    import duckdb  # noqa: PLC0415

    conn = duckdb.connect(str(db), read_only=True)
    try:
        columns: dict[str, set] = {}
        for table, column in conn.execute(
                "SELECT table_name, column_name FROM information_schema.columns").fetchall():
            columns.setdefault(table, set()).add(column)
        store = {"rows": {}, "seen": set(), "unstopped": set(), "measured_from": None,
                 "untied": 0, "merged": {}}
        if "real_agent_id" in columns.get("agent_run", ()):
            for row in conn.execute(
                    "SELECT real_agent_id, epoch(start_ts), epoch(end_ts), duration_s, active_s, "
                    "total_turns, model, input_tok, output_tok, cache_read, cache_write, "
                    "epoch(measured_at), "
                    + ("epoch(first_measured_at)" if "first_measured_at" in columns["agent_run"]
                       else "NULL")
                    + " FROM agent_run WHERE real_agent_id IS NOT NULL").fetchall():
                store["rows"][row[0]] = dict(zip(
                    ("start", "end", "duration", "active_s", "answers", "model",
                     "input", "output", "cache_read", "cache_write", "measured_at",
                     "first_measured_at"), row[1:]))
            earliest = "measured_at"
            if "first_measured_at" in columns["agent_run"]:  # a resumed agent moves measured_at
                earliest = "COALESCE(first_measured_at, measured_at)"
            first = conn.execute(f"SELECT epoch(min({earliest})) FROM agent_run").fetchone()[0]
            store["measured_from"] = first
            store["untied"] = conn.execute(
                "SELECT count(*) FROM agent_run WHERE real_agent_id IS NULL AND epoch(start_ts) >= ?",
                [since.timestamp()]).fetchone()[0]
        elif "agent_run" in columns:
            store["untied"] = conn.execute(
                "SELECT count(*) FROM agent_run WHERE epoch(start_ts) >= ?",
                [since.timestamp()]).fetchone()[0]
        if "agent_seen" in columns:
            store["seen"] = {r[0] for r in conn.execute(
                "SELECT real_agent_id FROM agent_seen").fetchall()}
            if "real_agent_id" in columns.get("agent_run", ()):
                store["unstopped"] = {
                    agent for agent, _, seen_at in agent_run_measured.end_not_seen(conn)
                    if seen_at >= since}
        if "metric_event" in columns:
            for tags, value in conn.execute(
                    "SELECT tags, value FROM metric_event "
                    "WHERE metric = 'time_to_merge_seconds' ORDER BY ts").fetchall():
                number = str(json.loads(tags).get("pr", "")) if tags else ""
                if number.isdigit():
                    store["merged"].setdefault(int(number), value)
        return store
    finally:
        conn.close()


def read_merged(source: Path | None, since: datetime) -> dict[int, float] | None:
    """{number: seconds from opened to merged} of PRs merged since *since*; None if unknown."""
    try:
        if source:
            prs = json.loads(Path(source).read_text())
        else:
            from fx_engine import _repo  # noqa: PLC0415

            done = subprocess.run(
                ["gh", "pr", "list", "--repo", _repo.CODE_REPO, "--state", "merged",
                 "--limit", "1000", "--json", "number,createdAt,mergedAt"],
                capture_output=True, text=True, timeout=120, check=True)
            prs = json.loads(done.stdout)

        def when(text: str) -> datetime:
            return datetime.fromisoformat(text.replace("Z", "+00:00"))

        return {p["number"]: (when(p["mergedAt"]) - when(p["createdAt"])).total_seconds()
                for p in prs if when(p["mergedAt"]) >= since}
    except Exception:  # noqa: BLE001 - no GitHub, no file: the numbers are not measured
        return None


def _line(number: str, result: str, detail: str = "") -> dict:
    return {"number": number, "result": result, "detail": detail}


def _each(number: str, total: int, wrong: list[str], note: str = "") -> dict:
    """One verdict over things compared one by one; *wrong* says each mismatch."""
    if not total:
        return _line(number, "not measured")
    if not wrong:
        return _line(number, "right", f"{total} of {total}{note}")
    named = "; ".join(wrong[:NAMED]) + (f"; and {len(wrong) - NAMED} more"
                                       if len(wrong) > NAMED else "")
    return _line(number, f"wrong for {len(wrong)} of {total}", named + note)


def _clock(seconds: float | None) -> str:
    if seconds is None:
        return "nothing"
    return datetime.fromtimestamp(seconds, timezone.utc).strftime("%m-%dT%H:%M:%S")


def compare(truth: dict, store: dict, merged: dict | None) -> list[dict]:
    begun = store["measured_from"]
    rows, lines = store["rows"], []
    real, missing, unseen_end, before, grew = {}, [], set(store["unstopped"]), 0, 0
    # Rows no transcript is left for, and rows whose counts have no known moment.
    gone = sum(1 for agent, row in rows.items()
               if agent not in truth and (row["end"] or 0) >= store.get("since", 0))
    undated = 0
    for agent, whole in sorted(truth.items()):
        row = rows.get(agent)
        if row is None and (begun is None or whole["end"] < begun):
            before += 1
        elif row is None and agent in store["seen"]:
            unseen_end.add(agent)
        elif row is None:
            missing.append(agent)
        elif row["measured_at"] is not None and whole["end"] > row["measured_at"] \
                and row["first_measured_at"] is None:
            # An earlier version kept the time of the first reading only, so
            # up to when these counts go is not known.
            undated += 1
        elif row["measured_at"] is not None and whole["end"] > row["measured_at"]:
            upto = agent_measure.measure(whole["path"], until=row["measured_at"])
            if upto:
                real[agent] = upto
                grew += 1
        else:
            real[agent] = whole
    note = f"; {grew} grew since, compared up to when recorded" if grew else ""
    if gone + undated:
        note += f"; {gone + undated} more not checked"
    lines.append(_each("agents with their own row", len(real) + len(missing),
                       [f"{a[:8]} has none" for a in missing]))

    def span(agent: str) -> float:
        return max(TOLERANCE * (real[agent]["end"] - real[agent]["start"]), 1.0)

    for name, column, value, shown in (
            ("start time", "start", lambda t: t["start"], _clock),
            ("end time", "end", lambda t: t["end"], _clock),
            ("duration", "duration", lambda t: t["end"] - t["start"], "{:.0f} s".format),
            ("active time", "active_s", lambda t: t["active_s"], "{:.0f} s".format)):
        wrong = []
        for agent in real:
            stored, true = rows[agent][column], value(real[agent])
            if stored is None or abs(stored - true) > span(agent):
                wrong.append(f"{agent[:8]} stored "
                             f"{'nothing' if stored is None else shown(stored)}, "
                             f"really {shown(true)}")
        lines.append(_each(name, len(real), wrong, note))
    for name, kind in (("answers (turns)", "answers"), ("input tokens", "input"),
                       ("output tokens", "output"), ("cache read tokens", "cache_read"),
                       ("cache write tokens", "cache_write"), ("model", "model")):
        compared = [a for a in real if kind != "model" or real[a]["model"]]
        lines.append(_each(name, len(compared), [
            f"{a[:8]} stored {rows[a][kind]}, really {real[a][kind]}"
            for a in compared if rows[a][kind] != real[a][kind]], note))

    if merged is None:
        lines += [_line("pull requests merged", "not measured", "GitHub could not be read"),
                  _line("time to merge", "not measured", "GitHub could not be read")]
    else:
        both = [n for n in merged if n in store["merged"]]
        lines.append(_each("pull requests merged", len(merged),
                           [f"#{n} not stored" for n in sorted(set(merged) - set(both))]))
        lines.append(_each("time to merge", len(both), [
            f"#{n} stored {store['merged'][n]:.0f} s, really {merged[n]:.0f} s"
            for n in sorted(both)
            if abs(store["merged"][n] - merged[n]) > max(TOLERANCE * merged[n], 1.0)]))

    for count, number, why in (
            (before, "agents from before measuring", "ran before the measured date"),
            (len(unseen_end), "agents with no stop reported",
             "started, end not seen; some may still be running"),
            (store.get("waiting", 0), "runs waiting to be written",
             "the next stop writes them"),
            (store.get("dropped", 0), "runs given up",
             f"could not be written in {agent_run_measured.MAX_TRIES} tries"),
            (store["untied"], "rows tied to no agent", "written before measuring"),
            (gone, "agents with no transcript", "gone or unreadable, not checked"),
            (undated, "rows from an earlier version",
             "worked on since, and up to when they were counted is not known")):
        if count:
            lines.append(_line(number, "not measured", f"{count}: {why}"))
    bad = [f"{agent[:8]} line {number}" for agent, whole in sorted(truth.items())
           for number in whole.get("bad_lines", ())]
    if bad:
        lines.append(_line("transcript lines skipped", "not measured",
                           f"{len(bad)}: " + "; ".join(bad[:NAMED])
                           + (f"; and {len(bad) - NAMED} more" if len(bad) > NAMED else "")))
    return lines


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="stats check", description=__doc__.split("\n")[0])
    parser.add_argument("command", nargs="?", choices=("check",), default="check")
    parser.add_argument("--days", type=int, default=7)
    parser.add_argument("--transcripts", type=Path, help="default: this project's own")
    parser.add_argument("--merged-prs", type=Path,
                        help="JSON list with number, createdAt, mergedAt (default: ask GitHub)")
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    # 1 means a number is wrong, so whatever keeps the check from running is 3.
    try:
        return _run(args)
    except ImportError as exc:
        why = f"this needs the Python package {exc.name or 'duckdb'}"
    except Exception as exc:  # noqa: BLE001 - said in a sentence, not a traceback
        if type(exc).__name__ == "IOException":  # duckdb's: held, or not a store
            why = "the stats store is held by another process or cannot be opened; try again"
        else:
            why = f"the check itself failed ({type(exc).__name__}: {exc})"
    print(f"not measured: {why}", file=sys.stderr)
    return 3


def _run(args: argparse.Namespace) -> int:
    db = store_path()
    if not db.exists():
        print(f"not measured: there is no stats store at {db}", file=sys.stderr)
        return 2
    since = datetime.now(timezone.utc) - timedelta(days=args.days)
    truth = read_truth(args.transcripts or transcripts_dir(), since.timestamp())
    store = read_store(db, since)
    notes = db.parent / "agent-stats-pending"
    store["waiting"] = sum(p.name.startswith("stopped-")
                           for p in agent_run_measured.pending(notes))
    store["dropped"] = len(list(notes.glob("*.dropped")))
    store["since"] = since.timestamp()
    lines = compare(truth, store, read_merged(args.merged_prs, since))
    begun = store["measured_from"]
    begun = datetime.fromtimestamp(begun, timezone.utc).isoformat(timespec="seconds") \
        if begun else None
    if args.json:
        print(json.dumps({"days": args.days, "measured_from": begun, "numbers": lines}, indent=2))
    else:
        print(f"stats check, last {args.days} days; measured from: {begun or 'nothing yet'}")
        for line in lines:
            detail = f"  ({line['detail']})" if line["detail"] else ""
            print(f"  {line['number']:<30} {line['result']}{detail}")
    return 1 if any(line["result"].startswith("wrong") for line in lines) else 0


if __name__ == "__main__":
    sys.exit(main())
