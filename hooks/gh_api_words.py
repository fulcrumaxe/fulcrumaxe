"""Reading the words of one `gh api` call, for hooks/sandbox_rules.py. Pure functions."""

from __future__ import annotations

import re
from typing import NamedTuple

_GH_API_SHORT = re.compile(r"^-i*([XHfFqtp])(.*)$", re.DOTALL)
_GH_API_LONG_WITH_VALUE = frozenset(
    ["method", "header", "field", "raw-field", "input", "jq", "template", "preview", "hostname", "cache"])


# A `<<` in here shifts a number: it opens no heredoc.
ARITHMETIC = r"\(\((?:[^()\n]|\([^()\n]*\))*\)\)"

# Arithmetic, a heredoc's opening, a quoted string, a comment, a continued line,
# a new line.
_PIECE = re.compile(
    rf"(?P<arithmetic>{ARITHMETIC})|"
    r"(?P<heredoc><<-?[ \t]*(?P<q>['\"]?)(?P<tag>\w+)(?P=q))"
    r"|(?P<quoted>\$'(?:\\.|[^'\\])*'|'[^']*'|\"(?:\\.|[^\"\\])*\")"
    r"|(?P<comment>(?<![^\s;|&(])#[^\n]*)"
    r"|(?P<continued>\\\n)"
    r"|(?P<escaped>\\.)"
    r"|(?P<newline>\n)",
    re.DOTALL,
)


def lines_as_commands(command: str) -> str:
    """*command* with each new line that ends a command written as `;`, and
    comments left out. New lines inside quotes and heredoc bodies stay."""
    # A list of pieces, and the last character that is not a space: looking at the
    # text built so far would copy it at every line.
    out: list[str] = []
    last = ""
    at, tags = 0, []

    def add(text: str) -> None:
        nonlocal last
        out.append(text)
        if text and not text.isspace():
            last = text.rstrip()[-1]

    nested = False  # a substitution inside double quotes: their ends are not certain
    while True:
        piece = _PIECE.search(command, at)
        if piece is None:
            add(command[at:])
            return "".join(out)
        add(command[at:piece.start()])
        at = piece.end()
        if piece["newline"]:
            body = at
            for tag in tags:  # the bodies start here, one after the other
                end = re.compile(rf"^\t*{tag}$", re.MULTILINE).search(command, at)
                at = end.end() if end else len(command)
            tags = []
            add("\n" + command[body:at] if at > body else "")
            if at > body:
                if at >= len(command):
                    return "".join(out)
                at += 1
            # after `|`, `&&` or `;` the command goes on, or has ended already
            add(" " if last in ("|", "&", ";", "(") else " ; ")
        elif piece["heredoc"]:
            tags.append(piece["tag"])
            add(piece[0])
        elif piece["continued"]:
            add(" ")
        elif piece["comment"]:
            # Keep it, and read on, where the `#` may still be inside quotes.
            if (nested and '"' in piece[0]) or command.endswith("\\ ", 0, piece.start()):
                add("#")
                at = piece.start() + 1
        else:
            quoted = piece["quoted"] or ""
            nested = nested or (quoted.startswith('"') and ("$(" in quoted or "`" in quoted))
            add(piece[0])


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
