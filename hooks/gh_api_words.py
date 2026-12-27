"""Reading the words of one `gh api` call, for hooks/sandbox_rules.py. Pure functions."""

from __future__ import annotations

import re
from typing import NamedTuple

_GH_API_SHORT = re.compile(r"^-i*([XHfFqtp])(.*)$", re.DOTALL)
_GH_API_LONG_WITH_VALUE = frozenset(
    ["method", "header", "field", "raw-field", "input", "jq", "template", "preview", "hostname", "cache"])


class GhApi(NamedTuple):
    endpoint: str
    methods: list[str]
    has_fields: bool


def read_gh_api(arguments: list[str]) -> GhApi:
    """What the words after `gh api` ask for."""
    endpoint, methods, has_fields = "", [], False
    i = 0
    while i < len(arguments):
        word = arguments[i]
        i += 1
        name = value = None
        short = _GH_API_SHORT.match(word)
        if word.startswith("--"):
            name, glued, value = word[2:].partition("=")
            if name not in _GH_API_LONG_WITH_VALUE:
                continue
            if not glued:
                value, i = (arguments[i] if i < len(arguments) else ""), i + 1
        elif short:
            name = {"X": "method", "f": "raw-field", "F": "field"}.get(short.group(1), "other")
            value = short.group(2).removeprefix("=")
            if not short.group(2):
                value, i = (arguments[i] if i < len(arguments) else ""), i + 1
        elif not word.startswith("-") and not endpoint:
            endpoint = word
        if name == "method":
            methods.append(value.upper())
        elif name in ("field", "raw-field", "input"):
            has_fields = True
    return GhApi(endpoint.strip("/"), methods, has_fields)
