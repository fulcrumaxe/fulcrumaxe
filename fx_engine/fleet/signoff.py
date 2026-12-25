"""Release a finished agent's fleet slot when it stops.

The SubagentStop hook pipes its payload here. The row is found by the spawn's
event id when the agent's transcript still carries it, and otherwise by project
and role (the payload's ``agent_type``): the text of the prompt does not have to
survive.

    python3 -m fx_engine.fleet.signoff <project_root> [<spawn_event_id>] < payload

One agent can stop more than once (it waits for background work and is resumed),
so each agent id releases one row, once. Which of two rows of the same role goes
does not matter: the count does.

Limits: an agent that is resumed after stopping is not counted as running again,
and a stop of an agent that never registered (started without spawn-agent.sh)
releases a row of its role if one is there.
"""
from __future__ import annotations

import json
import re
import sys
from datetime import datetime, timezone

from fx_engine.fleet import concurrency
from fx_engine.fleet.project_name import resolve_project_name

_NAME = re.compile(r"^[A-Za-z0-9_-]{1,64}$")


def _role(value: str) -> str:
    return value[3:] if value.startswith("fx-") else value


def release(project: str, agent: str, role: str, event_id: str = "") -> str:
    """Delete one row for this stopping *agent*; return its id, or ""."""
    conn = concurrency._open_db()
    try:
        conn.execute("BEGIN IMMEDIATE")
        conn.execute("CREATE TABLE IF NOT EXISTS released ("
                     "project_name TEXT NOT NULL, agent TEXT NOT NULL, released_at TEXT NOT NULL, "
                     "PRIMARY KEY (project_name, agent))")
        if agent and conn.execute("SELECT 1 FROM released WHERE project_name = ? AND agent = ?",
                                  (project, agent)).fetchone():
            conn.execute("COMMIT")
            return ""
        rows = conn.execute(
            "SELECT agent_id, role FROM agents WHERE project_name = ? AND agent_id NOT LIKE ? "
            "ORDER BY started_at", (project, concurrency.AGENT_TOOL_ID_PREFIX + "%")).fetchall()
        row = next((r[0] for r in rows if event_id and r[0] == event_id), "")
        if not row and agent and role:
            row = next((r[0] for r in rows if _role(r[1]) == _role(role)), "")
        if row:
            conn.execute("DELETE FROM agents WHERE project_name = ? AND agent_id = ?", (project, row))
            if agent:
                conn.execute("INSERT INTO released VALUES (?, ?, ?)",
                             (project, agent, datetime.now(timezone.utc).isoformat()))
        conn.execute("COMMIT")
        return row
    finally:
        conn.close()


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        payload = {}
    values = [str(payload.get(key) or "") if isinstance(payload, dict) else "" for key in ("agent_id", "agent_type")]
    agent, role = (v if _NAME.match(v) else "" for v in values)
    project = resolve_project_name(argv[1])
    if not project:
        return 1
    release(project, agent, role, argv[2] if len(argv) > 2 else "")
    concurrency.reap_stale()  # rows of sessions that are gone
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
