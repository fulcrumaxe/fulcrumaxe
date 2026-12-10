"""agent_stopped carries duration_s when the start is known, and omits it when not."""
import argparse
import datetime
import json
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, os.path.join(ROOT, "scripts", "lib"))
import engine_agent_events as eae  # noqa: E402


def write_events(state, evs):
    with open(os.path.join(state, "engine-events.jsonl"), "w") as f:
        for e in evs:
            f.write(json.dumps(e) + "\n")


def args(agent_id="a1"):
    return argparse.Namespace(agent_id=agent_id, role="executor", verdict="done", discussion="", pr="",
                              transcript="", session="", repo_root="")


def test_duration_from_start_and_link(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
    write_events(tmp_path, [
        {"kind": "agent_started", "spawn_id": "toolu_1", "ts": "2026-12-10T10:00:00.000Z"},
        {"kind": "agent_linked", "spawn_id": "toolu_1", "agent_id": "a1"}])
    now = datetime.datetime(2026, 12, 10, 10, 5, 30, tzinfo=datetime.timezone.utc).timestamp()
    assert eae.duration_of("a1", now) == 330
    f = eae.stopped(args())
    assert isinstance(f["duration_s"], int) and f["duration_s"] >= 0


def test_duration_omitted_when_start_unknown(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
    write_events(tmp_path, [{"kind": "agent_started", "spawn_id": "toolu_1", "ts": "2026-12-10T10:00:00.000Z"}])
    assert eae.duration_of("a1") is None  # never linked
    assert eae.stopped(args())["duration_s"] is None  # emit() drops None fields
    os.remove(tmp_path / "engine-events.jsonl")
    assert eae.duration_of("a1") is None  # no events file at all
