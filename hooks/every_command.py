"""Each command a piece of shell text runs, as its words.

Pure functions on the text, for hooks/sandbox_rules.py. It asks the same
questions of every command here, wherever it stands in the whole: on a later
line, behind a keyword, a brace or a wrapper, or started from a python program.
They only ever add a refusal.
"""

from __future__ import annotations

import ast
import os
import re
import shlex
import warnings
from typing import Callable, Iterator

from hooks.gh_api_words import lines_as_commands

_LEAD = frozenset(["if", "then", "elif", "else", "while", "until", "do", "!", "time", "{", "}"])
_ASSIGNMENT = re.compile(r"^[A-Za-z_]\w*\+?=")
_OPENER = re.compile(r"(?<!<)<<-?[ \t]*(['\"]?)\w+\1")
_SEPARATOR = re.compile(r"^(?=.*[;&|()`])[();&|`]+$")
# Options of each wrapper that take the next word as their value.
_WRAPPERS = {
    "sudo": frozenset(["-u", "-g", "-C", "-p", "-h", "-r", "-t"]),
    "xargs": frozenset(["-n", "-P", "-I", "-L", "-d", "-a", "-E", "-s"]),
    "flock": frozenset(["-w", "-E"]),
}
_RUNNERS = frozenset(["system", "popen", "run", "Popen", "call", "check_call", "check_output",
                      "getoutput", "getstatusoutput"])
_FIND_RUNS = ("-exec", "-execdir", "-ok")


class OutOfWords(Exception):
    """The text is too repetitive to read in the hook's time."""


class Budget:
    """How many words one judgement may read, however often it meets them. The
    hook has a time limit, and a hook that runs out of it lets the call through."""

    def __init__(self, words: int = 100_000) -> None:
        self.left = words

    def spend(self, words: int) -> None:
        self.left -= words
        if self.left < 0:
            raise OutOfWords


def _split(text: str, tokenize: Callable[[str], list[str]], budget: Budget) -> Iterator[list[str]]:
    words: list[str] = []
    tokens = tokenize(text)
    budget.spend(len(tokens))
    for word in tokens + [";"]:
        if _SEPARATOR.match(word):
            if words:
                yield words
            words = []
        else:
            words.append(word)


def _peel(words: list[str], budget: Budget) -> Iterator[list[str]]:
    """*words* without what stands in front of the command, and the commands a
    wrapper or `find -exec` hands on."""
    budget.spend(len(words))
    while words and (words[0] in _LEAD or _ASSIGNMENT.match(words[0])):
        words = words[1:]
    if not words:
        return
    name = os.path.basename(words[0])
    if name in ("env", "nohup", "nice", "command"):
        yield from _peel(words[1:], budget)
    elif name in ("timeout", "stdbuf", "setsid", "ionice"):
        rest = words[1:]
        while rest and (rest[0].startswith("-") or rest[0][:1].isdigit()):
            rest = rest[1:]
        yield from _peel(rest, budget)
    elif name in _WRAPPERS:
        rest = words[1:]
        while rest and rest[0].startswith("-"):
            rest = rest[2 if rest[0] in _WRAPPERS[name] else 1:]
        if name == "flock":
            rest = rest[1:]  # the lock file
            if rest[:1] == ["-c"] and len(rest) > 1:
                rest = ["sh", "-c", rest[1]]
        yield from _peel(rest, budget)
    else:
        yield words
        if name == "find":
            # Each stretch ends where the next one starts, so a `find` inside
            # one does not read the rest of the line again.
            start = None
            for at, word in enumerate(words + [";"]):
                if word in _FIND_RUNS or word in (";", "\\", "+"):
                    if start is not None:
                        yield from _peel(words[start:at], budget)
                    start = at + 1 if word in _FIND_RUNS else None


def commands(text: str, tokenize: Callable[[str], list[str]], budget: Budget) -> Iterator[list[str]]:
    """The words of each command in *text*, whose heredoc bodies are already
    taken out. A shell's `-c` text is read the same way."""
    for segment in _split(lines_as_commands(_OPENER.sub(" ", text)), tokenize, budget):
        for words in _peel(segment, budget):
            yield words
            if os.path.basename(words[0]) in ("bash", "sh", "zsh"):
                for at, word in enumerate(words[1:-1], 1):
                    if word.startswith("-") and not word.startswith("--") and word.endswith("c"):
                        yield from commands(words[at + 1], tokenize, budget)
                        break


def python_runs(source: str) -> Iterator[str]:
    """The commands a python program hands to the system, where it writes them
    out: `os.system("...")`, `subprocess.run([...])`."""
    try:
        # The program is someone else's text: its warnings are not the hook's.
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")
            tree = ast.parse(source)
    except (SyntaxError, ValueError):
        return
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call) or not node.args:
            continue
        name = getattr(node.func, "attr", getattr(node.func, "id", ""))
        if name not in _RUNNERS:
            continue
        first = node.args[0]
        if isinstance(first, ast.Constant) and isinstance(first.value, str):
            yield first.value
        elif isinstance(first, (ast.List, ast.Tuple)):
            yield shlex.join(
                item.value if isinstance(item, ast.Constant) and isinstance(item.value, str) else "_"
                for item in first.elts
            )
