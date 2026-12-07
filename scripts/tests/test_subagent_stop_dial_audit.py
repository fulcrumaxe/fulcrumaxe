"""scripts/tests/test_subagent_stop_dial_audit.py

The SubagentStop audit hook must scan only the finished sub-agent's own
transcript (`agent_transcript_path`), stream it, and never touch the parent
session's `transcript_path` (an 878 MB file once OOM-killed the host).

Each test runs the real hook as a subprocess with SANDBOX_MAIN_REPO_ROOT
pinned to a scratch root, so nothing is written to the live repo.
"""

from __future__ import annotations

import json
import os
import resource
import subprocess
import sys
from pathlib import Path

import pytest

HOOK = Path(__file__).resolve().parents[2] / "hooks" / "subagent_stop_dial_audit.py"
AGENT_LINE = {
    "type": "assistant",
    "message": {
        "content": [
            {
                "type": "tool_use",
                "id": "toolu_nested",
                "name": "Agent",
                "input": {"prompt": "spawn something"},
            }
        ]
    },
}


def _run(tmp_path, payload, env_extra=None, preexec=None):
    root = tmp_path / "root"
    wt = root / ".claude" / "worktrees" / "agent-x"
    wt.mkdir(parents=True, exist_ok=True)
    payload = {"cwd": str(wt), **payload}
    env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_")}
    env["SANDBOX_MAIN_REPO_ROOT"] = str(root)
    env.update(env_extra or {})
    proc = subprocess.run(
        [sys.executable, str(HOOK)],
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        env=env,
        preexec_fn=preexec,
    )
    rows = []
    for f in (root / ".autonomous-team" / "hook-events").glob("blocks-*.jsonl"):
        rows += [json.loads(line) for line in f.read_text().splitlines()]
    return proc, rows


def _write(path, events):
    path.write_text("".join(json.dumps(e) + "\n" for e in events))


def test_nested_message_content_agent_detected(tmp_path):
    sub = tmp_path / "agent.jsonl"
    _write(sub, [{"type": "user", "message": {"content": "hi"}}, AGENT_LINE])
    proc, rows = _run(tmp_path, {"agent_transcript_path": str(sub)})
    assert proc.returncode == 0
    assert len(rows) == 1
    assert rows[0]["tool_use_id"] == "toolu_nested"
    assert rows[0]["kind"] == "sandbox_block_agent_spawn"
    assert rows[0]["transcript_path"] == str(sub)


def test_top_level_content_agent_still_detected(tmp_path):
    sub = tmp_path / "agent.jsonl"
    _write(sub, [{"content": AGENT_LINE["message"]["content"]}])
    proc, rows = _run(tmp_path, {"agent_transcript_path": str(sub)})
    assert proc.returncode == 0
    assert [r["tool_use_id"] for r in rows] == ["toolu_nested"]


def test_parent_transcript_never_opened_when_agent_path_given(tmp_path):
    parent = tmp_path / "parent.jsonl"
    _write(parent, [AGENT_LINE])
    sub = tmp_path / "agent.jsonl"
    _write(sub, [{"type": "user", "message": {"content": "no spawns"}}])
    proc, rows = _run(
        tmp_path,
        {"transcript_path": str(parent), "agent_transcript_path": str(sub)},
    )
    assert proc.returncode == 0
    # The parent holds an Agent() call; if it had been read there would be a row.
    assert rows == []
    # A directory in place of the parent file would also be harmless; prove
    # the parent path is not even referenced in output.
    assert str(parent) not in proc.stderr


def test_no_fallback_to_transcript_path(tmp_path):
    parent = tmp_path / "parent.jsonl"
    _write(parent, [AGENT_LINE])
    proc, rows = _run(tmp_path, {"transcript_path": str(parent)})
    assert proc.returncode == 0
    assert rows == []


def test_env_override_used(tmp_path):
    override = tmp_path / "override.jsonl"
    _write(override, [AGENT_LINE])
    ignored = tmp_path / "ignored.jsonl"
    _write(ignored, [])
    proc, rows = _run(
        tmp_path,
        {"agent_transcript_path": str(ignored)},
        env_extra={"CLAUDE_SUBAGENT_TRANSCRIPT_PATH": str(override)},
    )
    assert proc.returncode == 0
    assert len(rows) == 1


def test_oversize_file_skipped_with_note(tmp_path):
    big = tmp_path / "big.jsonl"
    _write(big, [AGENT_LINE])
    with open(big, "ab") as fh:
        fh.truncate(201 * 1024 * 1024)  # sparse; over the 200 MB guard
    proc, rows = _run(tmp_path, {"agent_transcript_path": str(big)})
    assert proc.returncode == 0
    assert "exceeds" in proc.stderr
    # No spawn rows, but the skipped scan is on the record.
    assert [r["kind"] for r in rows] == ["subagent_stop_audit_skipped"]
    row = rows[0]
    assert row["reason"] == "oversize"
    assert row["size_bytes"] == 201 * 1024 * 1024
    assert row["transcript_path"] == str(big)
    assert row["source"] == "subagent_stop_dial_audit"
    assert row["cwd"] and row["ts"]


def test_memory_flat_on_large_transcript(tmp_path):
    big = tmp_path / "large.jsonl"
    filler = (json.dumps({"type": "user", "message": {"content": "x" * 1000}}) + "\n").encode()
    with open(big, "wb") as fh:
        for _ in range(150_000):  # ~150 MB, under the guard, no Agent lines
            fh.write(filler)
        fh.write((json.dumps(AGENT_LINE) + "\n").encode())
    assert 100 * 1024 * 1024 < big.stat().st_size < 200 * 1024 * 1024

    # Address-space cap far below the file size: a read_text() of the whole
    # file would raise MemoryError and the hook would find nothing.
    def limit():
        cap = 128 * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (cap, cap))

    proc, rows = _run(tmp_path, {"agent_transcript_path": str(big)}, preexec=limit)
    assert proc.returncode == 0, proc.stderr
    assert len(rows) == 1  # streamed through, found the trailing spawn


def test_agent_input_not_a_dict_still_writes_row(tmp_path):
    sub = tmp_path / "agent.jsonl"
    lines = []
    for i, bad in enumerate([None, "text", ["x"], {"prompt": 5}]):
        lines.append(
            {
                "message": {
                    "content": [
                        {"type": "tool_use", "id": f"t{i}", "name": "Agent", "input": bad}
                    ]
                }
            }
        )
    _write(sub, lines)
    proc, rows = _run(tmp_path, {"agent_transcript_path": str(sub)})
    assert proc.returncode == 0, proc.stderr
    assert [r["tool_use_id"] for r in rows] == ["t0", "t1", "t2", "t3"]
    assert rows[3]["attempted_target"] == "5"


def test_non_object_stdin_exits_zero(tmp_path):
    root = tmp_path / "root"
    root.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_")}
    env["SANDBOX_MAIN_REPO_ROOT"] = str(root)
    for raw in ("[1, 2]", "null", '"s"', "42"):
        proc = subprocess.run(
            [sys.executable, str(HOOK)],
            input=raw,
            capture_output=True,
            text=True,
            env=env,
        )
        assert proc.returncode == 0, (raw, proc.stderr)
