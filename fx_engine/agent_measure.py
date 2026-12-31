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
# The two cache write prices differ, so the split is kept per model.
_CACHE_SPLIT = {"cache_write_5m": "ephemeral_5m_input_tokens",
                "cache_write_1h": "ephemeral_1h_input_tokens"}
_VERDICTS = ("pass", "needs-fix", "fail", "skip")
_SHA = re.compile(r"[0-9a-f]{40}")
_OPEN, _CLOSE = "<!-- AGENT_OUTPUT -->", "<!-- /AGENT_OUTPUT -->"


def _regular_file(path: str):
    """Open *path* for reading unless it is a link, a pipe or a device."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise OSError(f"not a regular file: {path}")
    return os.fdopen(fd, errors="replace")


def _count(value) -> int:
    return value if isinstance(value, int) and value > 0 else 0


def measure(path: str, until: float | None = None, role: str = "") -> dict | None:
    """Times, answers and tokens of the agent whose transcript is *path*, of *role*.

    None when the file cannot be read or holds no dated line. A line that does
    not parse (a half-written last one) is skipped, as is one dated after *until*.
    A line nested too deep to read, or with an answer id that is not text, is
    skipped too and its number listed in "bad_lines".
    """
    stamps: list[float] = []
    answers: dict[str, tuple[str | None, dict]] = {}
    bad_lines: list[int] = []
    cwd, review, task = None, None, None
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
                    if cwd is None and isinstance(record.get("cwd"), str):
                        cwd = record["cwd"]
                    if task is None and record.get("type") == "user":
                        task = "\n".join(_texts(message))
                    if record.get("type") == "assistant" and "AGENT_OUTPUT" in line:
                        review = _envelope(message, task or "", role) or review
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
        # A faster or region-bound answer has its own price.
        name += "/fast" if usage.get("speed") == "fast" else ""
        name += "/us" if usage.get("inference_geo") == "us" else ""
        seen = models.setdefault(name, dict.fromkeys(
            ("answers",) + TOKEN_KINDS + tuple(_CACHE_SPLIT), 0))
        seen["answers"] += 1
        for kind, key in _USAGE.items():
            seen[kind] += _count(usage.get(key))
        split = usage.get("cache_creation")
        for kind, key in _CACHE_SPLIT.items():
            seen[kind] += _count(split.get(key)) if isinstance(split, dict) else 0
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
        "cwd": cwd,
        "review": review or {"pr": None, "head": None, "verdict": None},
        **{kind: sum(m[kind] for m in models.values()) for kind in TOKEN_KINDS},
    }


def _texts(message: dict):
    """The written text of a message: plain, in text parts, or handed to a tool."""
    content = message.get("content")
    if isinstance(content, str):
        yield content
    for part in content if isinstance(content, list) else []:
        if not isinstance(part, dict):
            continue
        given = part.get("input")
        text = part.get("text") or (given.get("message") if isinstance(given, dict) else None)
        if isinstance(text, str):
            yield text


def _blocks(text: str):
    """What stands between each result block's two marks. One pass over *text*."""
    for piece in text.split(_CLOSE)[:-1]:
        at = piece.rfind(_OPEN)
        if at >= 0:
            yield piece[at + len(_OPEN):]


def _envelope(message: dict, task: str = "", role: str = "") -> dict | None:
    """PR, reviewed head and verdict of the agent's own result block, if any.

    An answer may quote another agent's block beside its own. Of those naming the
    PR and head of *task*, one whose "agent" is *role* counts, and the last one:
    an agent's own block stands last.
    Only these three fields are kept. A head that is not a full sha is None.
    """
    found = []
    for text in _texts(message):
        for block in _blocks(text):
            block = block.strip().removeprefix("```json").removeprefix("```").removesuffix("```")
            try:
                told = json.loads(block)
                verdict, pr, head = told.get("verdict"), told.get("pr"), told.get("head_sha")
            except (ValueError, AttributeError, RecursionError):
                continue
            if verdict in _VERDICTS:
                own = bool(role) and str(told.get("agent")).rsplit(":", 1)[-1].lower() == role
                found.append((own, {
                    "pr": pr if type(pr) is int and 0 < pr < 2**31 else None,
                    "head": head if isinstance(head, str) and _SHA.fullmatch(head) else None,
                    "verdict": verdict}))

    def rank(entry: tuple) -> tuple:
        own, told = entry
        pr = told["pr"] and re.search(rf"(?:#|\bPR\s*|/pull/){told['pr']}\b", task)
        return bool(pr) + bool(told["head"] and told["head"] in task), own

    # max keeps the first of equals, so the last one is asked for first.
    return max(reversed(found), key=rank)[1] if found else None


def record_message(line: str) -> dict:
    """The "message" object of a transcript line, or an empty one."""
    try:
        message = json.loads(line).get("message")
    except (ValueError, AttributeError):
        return {}
    return message if isinstance(message, dict) else {}
