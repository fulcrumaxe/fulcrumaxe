"""Reading a command's words, for the few places hooks/sandbox_rules.py needs it.

Pure functions on the command text. harmless() answers "is the whole command on
the closed list"; when it cannot tell, it says no and the caller's refusal stands.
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
                if command[i] == "\\" and command[i + 1:i + 2] in ("$", "`", '"', "\\", "\n"):
                    text += command[i + 1:i + 2].replace("\n", "")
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


# ── The closed list of harmless commands ─────────────────────────────────────
#
# Nothing here says a command is harmful. harmless() says yes only when the whole
# command is one of these shapes; for anything else the guard's refusal stands.
#
#   1. `python3 <<'EOF'` on the first line, `EOF` on the last, and between them a
#      program that only handles text.
#   2. A chain (`&&`, `;`, new line, `|`) in which every command is one of:
#        bash -n / sh -n / bash -xn on files
#        python3 -m py_compile on files
#        python3 -c with a program that only handles text
#        cat, head, tail, wc, grep, ls, git status/diff/log/show
#        git commit, gh pr/issue/release comment/create/edit/review
#        the main checkout's .venv python (a .py file, -m pytest/unittest, -c as
#        above, --version) or its pytest
#      Only the readers and messages may stand after a `|`. No wrapper in front,
#      no `$`, no backquote, no input redirection.

_PYTHONS = frozenset(["python", "python3"])
_PY_PLAIN_FLAGS = frozenset(["-u", "-B", "-I", "-E", "-O", "-s"])
_SYNTAX_CHECK = frozenset(["-n", "-xn"])
_READERS = frozenset(["cat", "head", "tail", "wc", "grep", "ls"])
_GIT_READS = frozenset(["status", "diff", "log", "show"])
_CHAIN = frozenset(["&&", ";", "\n", "|"])
_OUTPUT = frozenset([">", ">>", ">&", "&>", "&>>"])
_VENV_PYTHON = re.compile(r"^python(3(\.\d+)?)?$")
_VENV_TEST_MODULES = frozenset(["pytest", "unittest"])
_HEREDOC_HEAD = re.compile(r"^python3?(?: -[uBIEOs])*(?: -)? <<(['\"])(\w+)\1(?: > [\w./-]+)?$")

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


def _text_heredoc(command: str) -> bool:
    lines = command.rstrip("\n").split("\n")
    head = _HEREDOC_HEAD.match(lines[0])
    if not head or len(lines) < 2 or lines[-1] != head.group(2) or head.group(2) in lines[1:-1]:
        return False
    return _only_handles_text("\n".join(lines[1:-1]))


def venv_program(word: str, folder: str, main_root: str) -> str:
    """"python" or "pytest" when *word* is that program of the main checkout's
    virtualenv, else ""."""
    if "/" not in word or not main_root or not folder:
        return ""
    full = os.path.normpath(os.path.join(folder, word))
    if os.path.dirname(full) != os.path.join(main_root, ".venv", "bin"):
        return ""
    name = os.path.basename(full)
    if name == "pytest":
        return name
    return "python" if _VENV_PYTHON.match(name) else ""


def _files(words: list[str]) -> bool:
    return bool(words) and not any(word.startswith(("-", "+")) for word in words)


def _harmless_one(texts: list[str], piped: bool, named, main_root: str, folder: str) -> bool:
    program, rest = texts[0], texts[1:]
    if program in _READERS or (program == "git" and bool(rest) and rest[0] in _GIT_READS):
        return True
    head = (program, rest[0] if rest else "")
    if head in _TEXT_FLAGS and (program != "gh" or (len(rest) > 1 and rest[1] in _GH_TEXT_VERBS)):
        return True
    if piped:
        return False  # nothing else is fed by a pipe
    if program in ("bash", "sh"):
        return bool(rest) and rest[0] in _SYNTAX_CHECK and _files(rest[1:])
    venv = venv_program(program, folder, main_root)
    if venv == "pytest":
        return not any(named(word) for word in rest)
    if program not in _PYTHONS and venv != "python":
        return False
    while rest and rest[0] in _PY_PLAIN_FLAGS:
        rest = rest[1:]
    if rest[:1] == ["-c"]:
        return len(rest) == 2 and _only_handles_text(rest[1])
    if not venv:
        return rest[:2] == ["-m", "py_compile"] and _files(rest[2:])
    if not rest or any(named(word) for word in rest):
        return False
    if rest in (["--version"], ["-V"]):
        return True
    if rest[0] == "-m":
        return len(rest) > 1 and rest[1] in _VENV_TEST_MODULES
    return rest[0].endswith(".py") and not rest[0].startswith("-")


def harmless(command: str, fragments: Iterable[str] = (), main_root: str = "", folder: str = "") -> bool:
    """True when the whole of *command* is on the closed list above. *fragments*
    are the script names a virtualenv program may not be handed."""
    fragments = tuple(fragments)

    def named(text: str) -> bool:
        return any(fragment in text for fragment in fragments)

    if "\r" in command:
        return False
    if _text_heredoc(command):
        return True
    lexed = lex(command)
    if lexed is None:
        return False
    words, comments = lexed
    bare = command
    for start, end in reversed(comments):
        bare = bare[:start] + bare[end:]
    if "$" in bare or "`" in bare or "<<" in bare:
        return False

    texts: list[str] = []
    piped = target = False
    for index, word in enumerate(words + [Word(";", ";", len(command), len(command), True)]):
        if not word.op:
            following = words[index + 1] if index + 1 < len(words) else None
            descriptor = word.raw.isdigit() and following is not None and following.op \
                and following.text in _OUTPUT and following.start == word.end
            if not target and not descriptor:
                texts.append(word.text)
            target = False
        elif word.text in _OUTPUT:
            target = True
        elif word.text in _CHAIN:
            if texts:
                if not _harmless_one(texts, piped, named, main_root, folder):
                    return False
                piped = False
            piped = piped or word.text == "|"
            texts, target = [], False
        else:
            return False
    return True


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
