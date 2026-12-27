#!/usr/bin/env python3
"""Name one stop of a subagent, apart from its other stops.

An agent can be resumed and stop again under the same event id. The key is
made from how far the agent's own transcript has got and from its last
message: the same stop delivered twice gives the same key, a later stop of the
same agent gives a new one.

    python3 stop_key.py [<own_transcript_path>] < SubagentStop payload

Prints "<key>|<head>": the key is 12 hex characters, or empty when neither
source is there; the head is the full commit sha the report names as
"head_sha", or empty.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import sys

from subagent_payload import extract_text, find_envelope

_SHA = re.compile(r"^[0-9a-f]{40}([0-9a-f]{24})?$")


def assistant_records(path: str) -> int:
    """Assistant records in the transcript; 0 when it cannot be read."""
    count = 0
    if not os.path.isfile(path):  # a pipe or a device would block or never end
        return 0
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


def last_message(payload: object) -> str:
    return extract_text(payload.get("last_assistant_message")) if isinstance(payload, dict) else ""


def report_head(payload: object) -> str:
    envelope = find_envelope(last_message(payload)) or {}
    head = envelope.get("head_sha")
    return head.lower() if isinstance(head, str) and _SHA.match(head.lower()) else ""


def stop_key(payload: object, transcript: str) -> str:
    last = last_message(payload)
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
    print(f"{stop_key(payload, argv[0] if argv else '')}|{report_head(payload)}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
