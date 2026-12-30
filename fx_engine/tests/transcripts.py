"""Invented agent transcripts for the stats tests."""

from __future__ import annotations

import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

BEGIN = datetime(2026, 3, 1, 12, 0, tzinfo=timezone.utc)


def at(seconds: float) -> str:
    return (BEGIN + timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")


def said(seconds: float, answer: str, model: str, tokens=(1, 10, 100, 5)) -> dict:
    """One line of an answer; tokens are (input, output, cache read, cache write)."""
    keys = ("input_tokens", "output_tokens", "cache_read_input_tokens",
            "cache_creation_input_tokens")
    return {"type": "assistant", "timestamp": at(seconds),
            "message": {"id": answer, "role": "assistant", "model": model,
                        "usage": dict(zip(keys, tokens)), "content": []}}


def told(seconds: float) -> dict:
    return {"type": "user", "timestamp": at(seconds), "message": {"role": "user", "content": "x"}}


def write(path: Path, records: list[dict], tail: str = "") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in records) + tail)
    return path
