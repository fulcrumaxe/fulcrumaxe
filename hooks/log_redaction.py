"""Take secrets out of command text before it is written to a local log.

One filter for every writer of command text. It reads shapes, so it is a safety
net and not a promise: a secret with no name, flag or known shape beside it
passes through.

``clean(text, limit)`` filters first and cuts second, so a cut can never leave
half a secret behind. If the filter itself fails, no command text comes back.

Standard library only: the hooks import it on every tool call.
"""

from __future__ import annotations

import re

MASK = "***REDACTED***"
UNAVAILABLE = "[command text not recorded: the secret filter failed]"

# Endings of a variable, option or field name whose value is a secret.
_NAME = (
    r"(?:token|secret|secrets|password|passwd|passphrase|credentials?"
    r"|api[_-]?key|access[_-]?key(?:[_-]?id)?|secret[_-]?key|private[_-]?key"
    r"|licen[cs]e[_-]?key|[_-](?:key|pat|pwd|auth))"
)
# Every quantifier that can meet a long run is bounded: these run over whole commands.
_FULL_NAME = r"(?<![\w-])(?:[\w-]{0,64}?)" + _NAME + r"(?![\w-])"
_VALUE = (
    r"""(?:\\"(?:[^"\\\n]|\\[^"\n])*(?:\\")?"""  # \"...\" inside an outer string
    r"""|\\'[^'\\\n]*(?:\\')?"""
    r'''|"(?:[^"\\\n]|\\.)*"?'''
    r"""|'[^'\n]*'?"""
    r"""|[^\s"';&|<>`]+)"""
)

# NAME=value, name: value, "name": "value"
_ASSIGNED = re.compile(
    r"(?i)(" + _FULL_NAME + r"""(?:\\?["'])?[ \t]{0,8}(?::=|=>|==|=|:)[ \t]{0,8})(""" + _VALUE + ")"
)
# --name value
_OPTION = re.compile(
    r"(?i)((?<![\w-])--(?:[\w-]{0,64}?)" + _NAME + r"(?![\w-])[ \t]{1,8})(?!-)(" + _VALUE + ")"
)
_AUTHORIZATION = re.compile(
    r"""(?i)(\bauthorization(?:\\?["'])?[ \t]{0,8}[:=][ \t]{0,8}(?:\\?["'])?"""
    r"(?:(?:bearer|token|basic|apikey)[ \t]{1,8})?)(" + _VALUE + ")"
)
_BEARER = re.compile(r"(?i)(\bbearer[ \t]{1,8})([A-Za-z0-9._~+/=-]{8,})")
# scheme://user:password@host, and a long token in place of the user name
_URL_PASSWORD = re.compile(
    r"""(?<![\w+.-])([A-Za-z][A-Za-z0-9+.-]{0,30}://[^\s/:@"'`]{0,128}:)([^\s/"'`]{1,256})(?=@)"""
)
_URL_TOKEN = re.compile(r"""(://)([^\s/:@"'`]{20,256})(?=@)""")
_CURL_USER = re.compile(r"""((?<!\S)(?:-u|--user)(?:[ \t]{1,8}|=)["']?[^\s:"']{1,128}:)([^\s"']+)""")
_KNOWN_SHAPES = re.compile(
    r"(?<![A-Za-z0-9])(?:"
    r"gh[pousr]_[A-Za-z0-9]{16,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|sk-[A-Za-z0-9_-]{20,}"
    r"|(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{10,}"
    r"|whsec_[A-Za-z0-9]{16,}"
    r"|xox[abposr]-[A-Za-z0-9-]{10,}"
    r"|(?:AKIA|ASIA)[0-9A-Z]{16}"
    r"|AIza[0-9A-Za-z_-]{30,}"
    r"|glpat-[0-9A-Za-z_-]{16,}"
    r"|npm_[A-Za-z0-9]{30,}"
    r"|eyJ[A-Za-z0-9_-]{8,512}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?"
    r")"
)
_PRIVATE_KEY = re.compile(
    r"-----BEGIN [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----.*?(?:-----END [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----|\Z)",
    re.DOTALL,
)
# $NAME, ${NAME} and $(command) say where a secret comes from, not what it is.
_REFERENCE = re.compile(r"\$\{?[A-Z_][A-Z0-9_]*\}?")


def _mask_value(match: re.Match[str]) -> str:
    value = match.group(2)
    inner = value.lstrip("\\\"'")
    bare = inner.rstrip("\\\"'")
    if not bare or inner.startswith((MASK, "$(")) or _REFERENCE.fullmatch(bare):
        return match.group(0)
    opening = value[: len(value) - len(inner)]
    closing = inner[len(bare):]
    return match.group(1) + opening + MASK + closing


def redact(text: str) -> str:
    """Return *text* with every secret this filter recognises masked."""
    text = _PRIVATE_KEY.sub(MASK, text)
    text = _KNOWN_SHAPES.sub(MASK, text)
    text = _URL_PASSWORD.sub(_mask_value, text)
    text = _URL_TOKEN.sub(_mask_value, text)
    text = _AUTHORIZATION.sub(_mask_value, text)
    text = _BEARER.sub(_mask_value, text)
    if "curl" in text:
        text = _CURL_USER.sub(_mask_value, text)
    text = _ASSIGNED.sub(_mask_value, text)
    return _OPTION.sub(_mask_value, text)


def clean(text: object, limit: int | None = None) -> str:
    """*text* filtered, then cut to *limit*. Never raises, never returns it unfiltered."""
    try:
        out = redact(str(text))
    except Exception:
        out = UNAVAILABLE
    return out if limit is None else out[:limit]
