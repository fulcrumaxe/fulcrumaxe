"""What one agent really did, counted from its own transcript.

One answer is written to a transcript as several lines, so usage is counted once
per answer id (the last line wins). Nothing here guesses: what the transcript
does not say is left out. No message text is kept.
"""

from __future__ import annotations

import json
import os
import re
import stat
from datetime import datetime

# A pause longer than LONG_PAUSE_S is not work (the agent was waiting to be
# resumed); shorter ones count up to PAUSE_CAP_S each.
LONG_PAUSE_S = 1800
PAUSE_CAP_S = 300

_USAGE = {"input": "input_tokens", "output": "output_tokens",
          "cache_read": "cache_read_input_tokens", "cache_write": "cache_creation_input_tokens"}
TOKEN_KINDS = tuple(_USAGE)
SYNTHETIC = "<synthetic>"  # written by the client itself, not by a model
MODEL_NAME = re.compile(r"[A-Za-z0-9._:/@<>\[\]-]{1,100}")
LARGEST = 2**63 - 1  # what a store column holds


def _regular_file(path: str):
    """Open *path* for reading unless it is a link, a pipe or a device."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(f"not a regular file: {path}")
    return os.fdopen(fd, errors="replace")


def _count(value) -> int:
    return value if isinstance(value, int) and value > 0 else 0


def measure(path: str, until: float | None = None) -> dict | None:
    """Times, answers and tokens of the agent whose transcript is *path*.

    None when the file cannot be read or holds no dated line. A line that does
    not parse (a half-written last one) is skipped, as is one dated after *until*.
    A line nested too deep to read, or with an answer id that is not text, is
    skipped too and its number listed in "bad_lines".
    """
    stamps: list[float] = []
    answers: dict[str, tuple[str | None, dict]] = {}
    bad_lines: list[int] = []
    try:
        with _regular_file(path) as handle:
            for number, line in enumerate(handle, 1):
                if '"timestamp"' not in line:
                    continue
                try:
                    message = record_message(line)
                    answer = message.get("id") if message.get("usage") else None
                    if answer and not isinstance(answer, str):
                        bad_lines.append(number)
                        continue
                    record = json.loads(line)
                    stamp = datetime.fromisoformat(
                        record["timestamp"].replace("Z", "+00:00")).timestamp()
                    if until is not None and stamp > until:
                        continue
                    stamps.append(stamp)
                except RecursionError:
                    bad_lines.append(number)
                    continue
                except (ValueError, KeyError, TypeError, AttributeError):
                    pass
                if answer:
                    answers[answer] = (message.get("model"), message["usage"])
    except OSError:
        return None
    if not stamps:
        return None
    stamps.sort()
    models: dict[str, dict[str, int]] = {}
    for model, usage in answers.values():
        if not isinstance(usage, dict):
            continue
        name = model if isinstance(model, str) and MODEL_NAME.fullmatch(model) else "unknown"
        seen = models.setdefault(name, dict.fromkeys(("answers",) + TOKEN_KINDS, 0))
        seen["answers"] += 1
        for kind, key in _USAGE.items():
            seen[kind] += _count(usage.get(key))
    real = [m for m in models if m not in (SYNTHETIC, "unknown")]
    if any(sum(m[kind] for m in models.values()) > LARGEST for kind in TOKEN_KINDS):
        return None  # an impossible count: not measured
    return {
        "start": stamps[0],
        "end": stamps[-1],
        "active_s": sum(min(b - a, PAUSE_CAP_S)
                        for a, b in zip(stamps, stamps[1:]) if b - a <= LONG_PAUSE_S),
        "answers": len(answers),
        "model": max(real, key=lambda m: models[m]["answers"]) if real else None,
        "models": models,
        "bad_lines": bad_lines,
        **{kind: sum(m[kind] for m in models.values()) for kind in TOKEN_KINDS},
    }


def record_message(line: str) -> dict:
    """The "message" object of a transcript line, or an empty one."""
    try:
        message = json.loads(line).get("message")
    except (ValueError, AttributeError):
        return {}
    return message if isinstance(message, dict) else {}
