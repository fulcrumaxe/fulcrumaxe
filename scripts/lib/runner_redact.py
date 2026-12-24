"""The cloud runner's redaction, ported, so a text can be made a fixed point of it.

The runner's judgeLine drops any engine event its own redaction (runner-protocol redact.ts, redactShapes) would change.
A free-text field therefore has to leave this engine already redacted by the same rules, with the same marker.
The shapes live in runner-redaction-shapes.json, generated from redact.ts by gen-runner-redaction-shapes.mts (see its
header for the command); this module only translates the JS regex sources to Python and applies them in the runner's
order. Re-run the generator when the runner's shapes change; tests/test_runner_redaction_sync.py checks the JSON
against a copy of redact.ts when RUNNER_REDACT_TS points at one.
"""
import json
import os
import re

_DIR = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(_DIR, "runner-redaction-shapes.json")) as _f:
    SHAPES = json.load(_f)
MARKER = SHAPES["marker"]

_PROSE = re.compile(r"[A-Za-z]{1,15}[.,;!?]?(?:[ \t]+[A-Za-z]{1,15}[.,;!?]?){2,}")
_AUTH_SCHEME = re.compile(r"(?:basic|bearer|digest|negotiate|ntlm|token|hmac|apikey|api-key|oauth|jwt|mac|hawk|bot)\b", re.I)


def _compile(source, flags):
    return re.compile(source.replace("[^]", r"[\s\S]"), re.I if "i" in flags else 0)


def _is_prose(text):
    t = text.rstrip()
    return len(t) <= 256 and _PROSE.fullmatch(t) is not None and not _AUTH_SCHEME.match(t)


def _steps():
    for src in SHAPES["token_shapes"]:
        yield _compile(src, "g"), MARKER, False
    for s in SHAPES["telemetry_shapes"]:
        yield _compile(s["source"], s["flags"]), s["replacement"], bool(s.get("prose"))


STEPS = list(_steps())


def redact(text):
    """redactShapes: every shape in the runner's order, with the runner's marker."""
    for rx, repl, prose in STEPS:
        def expand(m, rx=rx, repl=repl, prose=prose):
            if prose and _is_prose((m.group(2) or "") + ((m.group(3) or "") if rx.groups >= 3 else "")):
                return m.group(0)
            return (m.group(1) or "") + repl[2:] if repl.startswith("$1") else repl
        text = rx.sub(expand, text)
    return text
