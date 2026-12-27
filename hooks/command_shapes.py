"""Reading what a command really does, for the few places hooks/sandbox_rules.py needs it.

Pure functions on the command text. Each one answers "can this be shown to be
harmless"; when it cannot tell, it says no and the caller's refusal stands.
"""

from __future__ import annotations

import ast
import os
import re
from typing import Iterable, NamedTuple, Optional


class Word(NamedTuple):
    text: str  # as the program receives it
    raw: str  # as written
    start: int
    end: int
    op: bool = False  # a separator or a redirection, not an argument


_SEPARATORS = frozenset([";", "&&", "||", "|", "&", "\n", "(", ")", ";;", "|&"])
_OPERATOR = re.compile(r"&&|\|\||;;|\|&|&>>|&>|>>|>&|>\||<<<|<<|<&|<>|[;&|()<>\n]")


def lex(command: str) -> Optional[tuple[list[Word], list[tuple[int, int]]]]:
    """(words and operators, comment spans), or None when the text cannot be followed."""
    words: list[Word] = []
    comments: list[tuple[int, int]] = []
    i, n = 0, len(command)
    text, start = "", -1

    def close(end: int) -> None:
        nonlocal text, start
        if start >= 0:
            words.append(Word(text, command[start:end], start, end))
        text, start = "", -1

    while i < n:
        char = command[i]
        if char in " \t\r":
            close(i)
            i += 1
        elif char == "#" and start < 0:
            stop = command.find("\n", i)
            stop = n if stop < 0 else stop
            comments.append((i, stop))
            i = stop
        elif char == "\\":
            start = i if start < 0 else start
            text += command[i + 1:i + 2].replace("\n", "")
            i += 2
        elif char == "'":
            start = i if start < 0 else start
            stop = command.find("'", i + 1)
            if stop < 0:
                return None
            text += command[i + 1:stop]
            i = stop + 1
        elif char == '"':
            start = i if start < 0 else start
            i += 1
            while i < n and command[i] != '"':
                if command[i] == "`" or command.startswith("$(", i):
                    return None  # quotes nest inside a substitution
                if command[i] == "\\":
                    text += command[i + 1:i + 2]
                    i += 2
                else:
                    text += command[i]
                    i += 1
            if i >= n:
                return None
            i += 1
        elif char == "`" or command.startswith("$'", i) or command.startswith("${", i):
            return None  # a `#` in here does not mean what it means elsewhere
        else:
            found = _OPERATOR.match(command, i)
            if found:
                close(i)
                words.append(Word(found.group(), found.group(), i, found.end(), True))
                i = found.end()
            else:
                start = i if start < 0 else start
                text += char
                i += 1
    close(n)
    return words, comments


def _segments(words: list[Word]) -> Iterable[list[Word]]:
    segment: list[Word] = []
    for word in words:
        if word.op and word.text in _SEPARATORS:
            yield segment
            segment = []
        else:
            segment.append(word)
    yield segment


# ── Text that only talks about a command ─────────────────────────────────────

_TEXT_FLAGS = {
    ("gh", "pr"): ("--body", "-b", "--title", "-t"),
    ("gh", "issue"): ("--body", "-b", "--title", "-t"),
    ("gh", "release"): ("--notes", "-n", "--title", "-t"),
    ("git", "commit"): ("--message", "-m", "-am"),
}
_GH_TEXT_VERBS = frozenset(["comment", "create", "edit", "review"])


def _is_one_quoted_string(raw: str) -> bool:
    if len(raw) < 2 or raw[0] != raw[-1]:
        return False
    if raw[0] == "'":
        return "'" not in raw[1:-1]
    return raw[0] == '"' and "$" not in raw and not re.search(r'(?<!\\)"', raw[1:-1])


def without_inert_text(command: str) -> str:
    """*command* without shell comments and without the quoted body, title or
    message it hands to gh or git. The shell runs none of that."""
    if "<<" in command:
        return command
    lexed = lex(command)
    if lexed is None:
        return command
    words, spans = lexed[0], list(lexed[1])
    for segment in _segments(words):
        head = tuple(word.text for word in segment[:2])
        flags = _TEXT_FLAGS.get(head)
        if not flags or (head[0] == "gh" and (len(segment) < 3 or segment[2].text not in _GH_TEXT_VERBS)):
            continue
        for index, word in enumerate(segment):
            if word.raw in flags and index + 1 < len(segment):
                value = segment[index + 1]
                if _is_one_quoted_string(value.raw):
                    spans.append((value.start, value.end))
            elif "=" in word.raw:
                flag, value_raw = word.raw.split("=", 1)
                if flag in flags and flag.startswith("--") and _is_one_quoted_string(value_raw):
                    spans.append((word.start + len(flag) + 1, word.end))
    for start, end in sorted(spans, reverse=True):
        command = command[:start] + " " + command[end:]
    return command


# ── A script that is named but not run ───────────────────────────────────────

_QUOTED_HEREDOC = re.compile(r"<<(-)?[ \t]*(['\"])(\w+)\2")
_STDIN_PROGRAM = "__stdin_program__"
_ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_WRAPPERS = frozenset(["timeout", "nohup", "nice", "stdbuf", "setsid", "time", "ionice"])
_DURATION = re.compile(r"^[0-9]+[smhd]?$")
_SHELLS = frozenset(["bash", "sh", "zsh"])
_PY_NAME = re.compile(r"^(?:python|pypy)(?:[23](?:\.\d+)?)?$")


def is_python(word: str) -> bool:
    """The one rule for every check: *word* is a python interpreter, told by its
    basename, so with or without a path in front."""
    return bool(_PY_NAME.match(os.path.basename(word)))


_PY_PLAIN_FLAGS = frozenset(["-u", "-B", "-I", "-E", "-O", "-s"])
_SHELL_PLAIN_FLAGS = re.compile(r"^-[euxvn]+$")
_SHELL_SET_FLAG = re.compile(r"^-[euxv]*o$")
_SHELL_SET_VALUES = frozenset(["pipefail", "errexit", "nounset"])


def _command_index(texts: list[str]) -> Optional[int]:
    wrapped = False
    for index, text in enumerate(texts):
        if _ASSIGNMENT.match(text):
            continue
        if text in _WRAPPERS:
            wrapped = True
            continue
        if wrapped and (text.startswith("-") or _DURATION.match(text)):
            continue
        # `env X=1 prog` and `/usr/bin/env prog` run prog; with options of its own, env stays the command.
        following = texts[index + 1] if index + 1 < len(texts) else "-"
        if os.path.basename(text) == "env" and not following.startswith("-"):
            continue
        return index
    return None


def _without_python_heredocs(command: str) -> Optional[str]:
    """*command* with each program fed to python taken out, or None when a
    heredoc is anything else or its program does more than handle text."""
    lines = command.split("\n")
    kept: list[str] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        i += 1
        if "<<" not in line:
            kept.append(line)
            continue
        marker = _QUOTED_HEREDOC.search(line)
        if marker is None:
            return None
        head, tail = line[:marker.start()], line[marker.end():]
        lexed_head, lexed_tail = lex(head), lex(tail)
        if lexed_head is None or lexed_tail is None or "<<" in head + tail:
            return None
        texts = [word.text for word in list(_segments(lexed_head[0]))[-1]]
        at = _command_index(texts)
        if at is None or not is_python(texts[at]):
            return None
        rest = texts[at + 1:]
        while rest and rest[0] in _PY_PLAIN_FLAGS:
            rest = rest[1:]
        if rest and rest[0] != "-":
            return None
        if any(word.op and word.text in _SEPARATORS for word in lexed_tail[0]):
            return None
        body: list[str] = []
        while i < len(lines):
            current = lines[i]
            i += 1
            if (current.lstrip("\t") if marker.group(1) else current) == marker.group(3):
                break
            body.append(current)
        else:
            return None
        if not _only_handles_text("\n".join(body)):
            return None
        kept.append(f"{head} {_STDIN_PROGRAM} {tail}")
    return "\n".join(kept)


_TEXT_MODULES = frozenset(["re", "json", "textwrap", "pathlib"])
_TEXT_BUILTINS = frozenset(
    "print len str repr int float bool list dict set tuple sorted min max sum enumerate range zip "
    "reversed open isinstance any all abs Path".split())
_TEXT_ATTRIBUTES = frozenset(
    "read write read_text write_text replace split rsplit splitlines join strip lstrip rstrip format "
    "count find index startswith endswith lower upper sub search match findall finditer compile escape "
    "group groups loads dumps load dump append get items keys values exists dedent Path "
    "DOTALL MULTILINE IGNORECASE M S I".split())
_REFUSED_NAMES = frozenset(
    "eval exec compile getattr setattr delattr globals locals vars input breakpoint help".split())


def _only_handles_text(body: str) -> bool:
    """True when a python program can only read, change and write text."""
    try:
        tree = ast.parse(body)
    except (SyntaxError, ValueError):
        return False
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef, ast.Lambda, ast.Await,
                             ast.Yield, ast.YieldFrom, ast.Global, ast.Nonlocal)):
            return False
        if isinstance(node, ast.Import):
            if any(alias.name not in _TEXT_MODULES or alias.asname for alias in node.names):
                return False
        elif isinstance(node, ast.ImportFrom):
            if node.module != "pathlib" or any(alias.name != "Path" or alias.asname for alias in node.names):
                return False
        elif isinstance(node, ast.Name):
            if node.id in _REFUSED_NAMES or node.id.startswith("__"):
                return False
        elif isinstance(node, ast.Attribute):
            if node.attr not in _TEXT_ATTRIBUTES:
                return False
        elif isinstance(node, ast.Call):
            if isinstance(node.func, ast.Name):
                if node.func.id not in _TEXT_BUILTINS:
                    return False
            elif not isinstance(node.func, ast.Attribute):
                return False
    return True


def _segment_only_names(segment: list[Word], named) -> bool:
    texts: list[str] = []
    reads_input = skip = False
    for word in segment:
        if word.op:
            reads_input = reads_input or word.text.startswith("<")
            skip = not word.text.startswith("<")  # the file an output goes to
            continue
        if not skip:
            texts.append(word.text)
        skip = False
    if not any(named(text) for text in texts):
        return True
    at = _command_index(texts)
    if at is None:
        return False
    program, rest = texts[at], texts[at + 1:]
    # xargs, command, env and exec run what follows them.
    if named(program) or os.path.basename(program) in ("source", ".", "env", "exec", "xargs", "command"):
        return False
    if program not in _SHELLS and not is_python(program):
        return True
    if reads_input:
        return False

    def runs_a_file(path: str, ending: str) -> bool:
        return path.endswith(ending) and "$" not in path and not named(path)

    if is_python(program):
        while rest and rest[0] in _PY_PLAIN_FLAGS:
            rest = rest[1:]
        if not rest:
            return False
        if rest[0] == _STDIN_PROGRAM:  # a heredoc, already read above
            return True
        if rest[0] == "-c":
            return len(rest) > 1 and _only_handles_text(rest[1])
        if rest[0] == "-":
            return rest[1:2] == [_STDIN_PROGRAM] or rest[-1] == _STDIN_PROGRAM
        if rest[0] == "-m":
            return rest[1:2] == ["py_compile"]
        return runs_a_file(rest[0], ".py")

    syntax_check = False
    while rest and rest[0][:1] in ("-", "+"):
        if _SHELL_PLAIN_FLAGS.match(rest[0]):
            syntax_check = syntax_check or "n" in rest[0]
            rest = rest[1:]
        elif _SHELL_SET_FLAG.match(rest[0]) and rest[1:2] and rest[1] in _SHELL_SET_VALUES:
            rest = rest[2:]
        else:
            return False
    if syntax_check:
        return True
    return bool(rest) and runs_a_file(rest[0], ".sh")


def only_names(command: str, fragments: Iterable[str]) -> bool:
    """True when every place *command* mentions one of *fragments* hands it to a
    program as data: a syntax check, an argument of another script, or text in a
    python program that only handles text."""
    fragments = tuple(fragments)

    def named(text: str) -> bool:
        return any(fragment in text for fragment in fragments)

    remaining = _without_python_heredocs(command)
    if remaining is None or "$(" in remaining or "<(" in remaining or ">(" in remaining:
        return False
    lexed = lex(remaining)
    if lexed is None:
        return False
    return all(_segment_only_names(segment, named) for segment in _segments(lexed[0]))


# ── gh api ───────────────────────────────────────────────────────────────────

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


# ── The project's own virtualenv ─────────────────────────────────────────────

_VENV_PYTHON = re.compile(r"^python(3(\.\d+)?)?$")
_VENV_TEST_MODULES = frozenset(["pytest", "unittest"])


def venv_runner(tokens: list[str], at: int, folder: str, main_root: str) -> Optional[int]:
    """*at* when the command there is the main checkout's virtualenv python or
    pytest running a program or the tests: it is run, not written to."""
    program = tokens[at]
    if "/" not in program or tokens.count(program) != 1:
        return None
    full = os.path.normpath(os.path.join(folder, program))
    if os.path.dirname(full) != os.path.join(main_root, ".venv", "bin"):
        return None
    name = os.path.basename(full)
    if name == "pytest":
        return at
    if not _VENV_PYTHON.match(name):
        return None
    rest = tokens[at + 1:]
    while rest and rest[0] in _PY_PLAIN_FLAGS:
        rest = rest[1:]
    if not rest or rest[0] in ("-V", "--version", "-c", "-") or rest[0].startswith("<"):
        return at
    if rest[0] == "-m":
        return at if rest[1:2] and rest[1] in _VENV_TEST_MODULES else None
    return at if not rest[0].startswith("-") and rest[0].endswith(".py") else None
