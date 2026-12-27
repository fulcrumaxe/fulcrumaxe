#!/usr/bin/env python3
"""Name one stop of a subagent, apart from its other stops.

An agent can be resumed and stop again under the same event id. The key is
made from how far the agent's own transcript has got and from its last
message: the same stop delivered twice gives the same key, a later stop of the
same agent gives a new one.

    python3 stop_key.py [<own_transcript_path>] < SubagentStop payload

Prints 12 hex characters, or nothing when neither source is there.
"""
from __future__ import annotations

import hashlib
import json
import sys


def assistant_records(path: str) -> int:
    """Assistant records in the transcript; 0 when it cannot be read."""
    count = 0
    try:
        with open(path, errors="replace") as fh:
            for line in fh:
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                message = obj.get("message")
                role = message.get("role") if isinstance(message, dict) else obj.get("role")
                if role == "assistant":
                    count += 1
    except OSError:
        return 0
    return count


def stop_key(payload: object, transcript: str) -> str:
    last = payload.get("last_assistant_message") if isinstance(payload, dict) else None
    last = last if isinstance(last, str) else ""
    named = payload.get("agent_transcript_path") if isinstance(payload, dict) else None
    count = assistant_records(named) if isinstance(named, str) and named else 0
    if not count and transcript:
        count = assistant_records(transcript)
    if not count and not last:
        return ""
    return hashlib.sha256(f"{count}\0{last}".encode("utf-8", "replace")).hexdigest()[:12]


def main(argv: list[str]) -> int:
    try:
        payload = json.load(sys.stdin)
    except ValueError:
        payload = {}
    print(stop_key(payload, argv[0] if argv else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
