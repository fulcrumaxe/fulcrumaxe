"""Take secrets out of command text before it is written to a local log.

One filter for every writer of command text. It reads shapes, so it is a safety
net and not a promise: a secret with no name, flag or known shape beside it
passes through.

``clean(text, limit)`` filters first and cuts second, so a cut can never leave
half a secret behind. If the filter itself fails, no command text comes back.
A dict or list goes in as it is: each text in it is filtered on its own and only
then written out. Made into text first, its quotes and backslashes hide values.

    ... | python3 hooks/log_redaction.py [limit]     filters stdin

Standard library only: the hooks import it on every tool call.
"""

from __future__ import annotations

import json
import re
import sys

MASK = "***REDACTED***"
UNAVAILABLE = "[command text not recorded: the secret filter failed]"

# Endings of a variable, option or field name whose value is a secret.
_NAME = (
    r"(?:token|secret|secrets|password|passwd|passphrase|credentials?"
    r"|api[_-]?key|access[_-]?key(?:[_-]?id)?|secret[_-]?key|private[_-]?key"
    r"|licen[cs]e[_-]?key|[_-](?:key|pat|pwd|pw|auth|pass)"
    # dbPass, and PASS on its own where something is assigned to it
    r"|(?-i:(?<=[a-z0-9])(?:Pass|Pw))"
    r"""|(?<![A-Za-z0-9])(?-i:PASS)(?=\\?["']?\]?[ \t]{0,8}[+?]?=))"""
    # GITHUB_TOKEN2, API_TOKEN_PROD, SECRET_KEY_BASE, TOKEN_VALUE
    r"(?:[_-]?\d{1,3}|[_-](?:base|prod|production|dev|staging|test|live|ci|old|new|value))*"
)
# Every quantifier that can meet a long run is bounded: these run over whole commands.
_FULL_NAME = r"(?<![\w-])(?:[\w-]{0,64}?)" + _NAME + r"(?![\w-])"

# Commands whose option of one letter, or a common word, takes a secret.
_FLAGGED = re.compile(
    r"(?<![\w-])(?:vercel(?![\w-])[^\n;&|]{0,200}?[ \t]-t[ \t]{1,8}"
    r"|docker[ \t]{1,8}login(?![\w-])[^\n;&|]{0,200}?[ \t]-p(?:[ \t]{1,8}|=)?"
    r"|gh[ \t]{1,8}secret[ \t]{1,8}set(?![\w-])[^\n;&|]{0,200}?[ \t](?:--body|-b)(?:[ \t]{1,8}|=))"
)
# ?key=value in an address
_QUERY_KEY = re.compile(r"""([?&](?:key|sig|signature|auth)=)([^&#\s"'\\;|<>`]+)""")

# Each of these finds where a value starts. _value() below finds where it ends.
# NAME=value, name: value, "name": "value", environ['NAME']='value'
_ASSIGNED = re.compile(
    # not "::", as in a test's name
    r"(?i)" + _FULL_NAME + r"""(?P<key>\\?["'])?\]?"""
    # a written type in between, as in  token: str = 'x'
    # (only words that are types: anything else after the colon is the value)
    r"(?:[ \t]{0,8}:[ \t]{0,8}(?:str|string|bytes|SecretStr|Final(?:\[str\])?|Optional\[(?:str|bytes|SecretStr)\])"
    r"(?:[ \t]?\|[ \t]?(?:None|null|undefined|str|bytes))?(?=[ \t]{1,8}=(?!=)))?"
    r"[ \t]{0,8}(?::=|=>|==|\+=|\?=|=|:(?!:))[ \t]{0,8}"
)
# fish and csh:  set -x NAME value, setenv NAME value
_SET = re.compile(
    r"(?i)(?<![\w-])(?:setenv|set[ \t]{1,4}-[A-Za-z]{0,4}x[A-Za-z]{0,4})[ \t]{1,8}" + _FULL_NAME + r"[ \t]{1,8}"
)
# The name of a field whose whole value is the secret.
_SECRET_FIELD = re.compile(r"(?i)authorization|(?:[\w-]{0,64}?)" + _NAME)
# --name value, also with the value on the next line
_OPTION = re.compile(
    r"(?i)(?<![\w-])--(?:[\w-]{0,64}?)" + _NAME + r"(?![\w-])(?:[ \t]|\\\r?\n){1,8}(?!--)"
)
_AUTHORIZATION = re.compile(
    r"""(?i)\bauthorization(?P<key>\\?["'])?[ \t]{0,8}[:=][ \t]{0,8}(?P<quote>\\?["'])?"""
    r"(?P<scheme>(?:bearer|token|basic|apikey|api-key|digest|bot|key|oauth)[ \t]{1,8})?"
)
_CURL_USER = re.compile(
    r"""(?<!\S)(?:-[A-Za-z]{0,8}u|--user)(?:[ \t]{1,8}|=)?(?P<quote>\$?["'])?[^\s:"'-][^\s:"']{0,127}:"""
)
# curl -u KEY:  with no password, the name before the colon is the key
_CURL_KEY = re.compile(
    r"""(?<!\S)((?:-[A-Za-z]{0,8}u|--user)(?:[ \t]{1,8}|=)?(?:\$?["'])?)([^\s:"'-][^\s:"']{0,127})(?=:(?:["'\s]|$))"""
)
_BEARER = re.compile(r"(?i)(\bbearer[ \t]{1,8})([A-Za-z0-9._~+/=-]{8,})")
# scheme://user:password@host, and a long token in place of the user name
_URL_PASSWORD = re.compile(
    r"""(?<![\w+.-])([A-Za-z][A-Za-z0-9+.-]{0,30}://[^\s/:@"'`]{0,128}:)([^\s/"'`]{1,256})(?=@)"""
)
_URL_TOKEN = re.compile(r"""(://)([^\s/:@"'`]{20,256})(?=@)""")
_KNOWN_SHAPES = re.compile(
    # also straight after a written-out \n, as in a file's content shown as text
    r"(?:(?<![A-Za-z0-9])|(?<=\\[nrt]))(?:"
    r"gh[pousr]_[A-Za-z0-9]{16,}"
    r"|github_pat_[A-Za-z0-9_]{20,}"
    r"|sk-[A-Za-z0-9_-]{20,}"
    r"|(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{10,}"
    r"|whsec_[A-Za-z0-9]{16,}"
    r"|xox[abposr]-[A-Za-z0-9-]{10,}"
    r"|xapp-[A-Za-z0-9-]{10,}"
    r"|(?:AKIA|ASIA)[0-9A-Z]{16}"
    r"|AIza[0-9A-Za-z_-]{30,}"
    r"|glpat-[0-9A-Za-z_-]{16,}"
    r"|npm_[A-Za-z0-9]{30,}"
    r"|eyJ[A-Za-z0-9_-]{8,512}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?"
    r")"
)
_KEY_HEAD = re.compile(r"-----BEGIN [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----")
_KEY_END = re.compile(r"-----END [A-Z ]{0,30}PRIVATE KEY(?: BLOCK)?-----")
# What makes the text after a header a key and not a mention of one: a long run
# of key characters, a line of them however short, or the closing line.
_KEY_LIKE = re.compile(
    r"(?:\s|\\[nr])[A-Za-z0-9+/]{16}|(?:\n|\\n)[ \t]{0,32}[A-Za-z0-9+/]{4,}={0,2}(?![^\s\\\"'])|-----END "
)
# $NAME, ${NAME} and $(command) say where a secret comes from, not what it is.
_REFERENCE = re.compile(r"\$\{?[A-Z_][A-Z0-9_]*\}?")

# The parts a shell word is made of. Written so that a long input stays linear.
_DOUBLE_END = re.compile(r'[^"\\]*(?:\\.[^"\\]*)*"', re.DOTALL)
_ANSI_END = re.compile(r"[^'\\]*(?:\\.[^'\\]*)*'", re.DOTALL)
_PLAIN = re.compile(r"""[^\s"'\\;&|<>`$]+""")
_PAREN = re.compile(r"[()]")
_NEXT_WORD = re.compile(r"[ \t]{1,8}(?![-\s])")
_STOP = frozenset(" \t\r\n;&|<>`")


def _closing_paren(text: str, i: int) -> int:
    """Past the `)` that closes the `$(` at *i*, or the end of the text."""
    depth = 0
    for found in _PAREN.finditer(text, i + 1):
        depth += 1 if found.group() == "(" else -1
        if not depth:
            return found.end()
    return len(text)


def _piece(text: str, i: int) -> int:
    """Past the one part of a word that starts at *i*. An unclosed quote runs to the end."""
    char, pair = text[i], text[i:i + 2]
    if pair == "$(":
        return _closing_paren(text, i)
    if pair == "$'":
        found = _ANSI_END.match(text, i + 2)
        return found.end() if found else len(text)
    if char == '"' or pair == '$"':
        found = _DOUBLE_END.match(text, i + (2 if char == "$" else 1))
        return found.end() if found else len(text)
    if char == "'":
        end = text.find("'", i + 1)
        return len(text) if end < 0 else end + 1
    if char == "\\":
        return min(i + 2, len(text))
    found = _PLAIN.match(text, i)
    return found.end() if found else i + 1


def _word_end(text: str, i: int, quotes: bool = True) -> int:
    """Past the word at *i*: all the parts glued together."""
    while i < len(text) and text[i] not in _STOP and (quotes or text[i] not in "\"'"):
        i = _piece(text, i)
    return i


def _closer(text: str, i: int, quote: str) -> int:
    """Where the quote that is already open at *i* closes, or -1."""
    if quote != '"':
        return text.find(quote, i)
    while i < len(text):
        if text[i] == '"':
            return i
        if text.startswith("$(", i):
            i = _closing_paren(text, i)
        else:
            i += 2 if text[i] == "\\" else 1
    return -1


def _only_refers(value: str) -> bool:
    i = 0
    while i < len(value):
        found = _REFERENCE.match(value, i)
        if found:
            i = found.end()
        elif value.startswith("$(", i) and value.endswith(")"):
            i = _closing_paren(value, i)
        else:
            return False
    return True


def _masked(value: str) -> str:
    """What to write in place of *value*. A lone quoted string keeps its quotes."""
    for quote in ('\\"', "\\'", '"', "'"):
        if len(value) >= 2 * len(quote) and value.startswith(quote) and value.endswith(quote):
            inner = value[len(quote):-len(quote)]
            if quote not in inner:
                return value if inner == MASK or _only_refers(inner) else quote + MASK + quote
    return value if value == MASK or _only_refers(value) else MASK


def _value(text: str, start: int, quote: str, keyed: bool) -> tuple[int, str]:
    """(where the value at *start* ends, what to write for it). *quote* is one
    already open there; *keyed* says the name itself was quoted, as in JSON."""
    if quote in ('"', "'"):
        close = _closer(text, start, quote)
        if close < 0:
            return len(text), MASK
        inner = text[start:close]
        end = _word_end(text, close + 1)
        if end == close + 1:  # nothing is glued on: keep the closing quote
            return close, inner if inner == MASK or _only_refers(inner) else MASK
        return end, MASK
    if text.startswith(('\\"', "\\'"), start):  # a quoted string inside another one
        close = text.find(text[start:start + 2], start + 2)
        end = len(text) if close < 0 else _word_end(text, close + 2, quotes=False)
    elif keyed and text[start:start + 1] in ('"', "'") and text[_piece(text, start):][:1] in ("}", "]", ","):
        end = _piece(text, start)
    else:
        end = _word_end(text, start)
    return end, _masked(text[start:end])


def _outer_quote(text: str, match: re.Match[str]) -> str:
    """The quote that opened just before the name, as in "NAME=value"."""
    before = text[max(match.start() - 1, 0):match.start()]
    return before if before in ('"', "'") and not match.group("key") else ""


def _each(pattern: re.Pattern[str], text: str, value_of) -> str:
    """Replace the value after every match of *pattern*, in one pass."""
    out: list[str] = []
    done = at = 0
    while True:
        match = pattern.search(text, at)
        if match is None:
            break
        start = match.end()
        end, new = value_of(match, start)
        if end > start:
            out.append(text[done:start] + new)
            done = end
        at = max(end, start, match.start() + 1)
    out.append(text[done:])
    return "".join(out)


def _assigned(text: str) -> str:
    return _each(_ASSIGNED, text, lambda m, start: _value(text, start, _outer_quote(text, m), bool(m.group("key"))))


def _option(text: str) -> str:
    return _each(_OPTION, text, lambda _m, start: _value(text, start, "", False))


def _curl_user(text: str) -> str:
    text = _CURL_KEY.sub(_mask_group, text)
    return _each(_CURL_USER, text, lambda m, start: _value(text, start, (m.group("quote") or "")[-1:], False))


def _authorization(text: str) -> str:
    def value_of(match: re.Match[str], start: int) -> tuple[int, str]:
        quote = match.group("quote") or ""
        if quote.startswith("\\"):
            close = text.find(quote, start)
            end = len(text) if close < 0 else close
            return end, _masked(text[start:end])
        quote = quote or _outer_quote(text, match)
        end, new = _value(text, start, quote, False)
        if quote or match.group("scheme"):
            return end, new
        # An unknown scheme is a word of its own: the word after it goes too.
        after = _NEXT_WORD.match(text, end)
        if after:
            following = _word_end(text, after.end())
            word = text[after.end():following]
            if word and "://" not in word and not _only_refers(word):
                return following, MASK
        return end, new

    return _each(_AUTHORIZATION, text, value_of)


def _mask_group(match: re.Match[str]) -> str:
    value = match.group(2)
    return match.group(0) if value == MASK or _only_refers(value) else match.group(1) + MASK


def _private_keys(text: str) -> str:
    out: list[str] = []
    done = 0
    for head in _KEY_HEAD.finditer(text):
        if head.start() < done or not _KEY_LIKE.search(text, head.end(), head.end() + 600):
            continue
        out.append(text[done:head.start()] + MASK)
        end = _KEY_END.search(text, head.end())
        done = end.end() if end else len(text)
    out.append(text[done:])
    return "".join(out)


def _flagged(text: str) -> str:
    return _each(_FLAGGED, text, lambda _m, start: _value(text, start, "", False))


def redact(text: str) -> str:
    """Return *text* with every secret this filter recognises masked."""
    text = _private_keys(text)
    text = _KNOWN_SHAPES.sub(MASK, text)
    text = _URL_PASSWORD.sub(_mask_group, text)
    text = _URL_TOKEN.sub(_mask_group, text)
    text = _QUERY_KEY.sub(_mask_group, text)
    text = _flagged(text)
    text = _authorization(text)
    text = _BEARER.sub(_mask_group, text)
    if "curl" in text:
        text = _curl_user(text)
    text = _assigned(text)
    text = _each(_SET, text, lambda _m, start: _value(text, start, "", False))
    return _option(text)


def _filtered(value: object, name: str = "") -> object:
    """*value* with every text in it filtered; *name* is the field it sits under."""
    if isinstance(value, str):
        if value and _SECRET_FIELD.fullmatch(name) and not _only_refers(value):
            return MASK
        return redact(value)
    if isinstance(value, dict):
        return {redact(str(key)): _filtered(item, str(key)) for key, item in value.items()}
    if isinstance(value, (list, tuple)):
        return [_filtered(item, name) for item in value]
    return value if value is None or isinstance(value, (bool, int, float)) else redact(str(value))


def clean(text: object, limit: int | None = None) -> str:
    """*text* filtered, then cut to *limit*. Never raises, never returns it unfiltered.

    Give it the dict or list itself, not the text of one.
    """
    try:
        if isinstance(text, (dict, list, tuple)):
            out = json.dumps(_filtered(text), ensure_ascii=False)
        else:
            out = redact(str(text))
    except Exception:
        out = UNAVAILABLE
    return out if limit is None else out[:limit]


if __name__ == "__main__":
    raw = sys.stdin.buffer.read().decode("utf-8", "replace")  # a command's output can be anything
    sys.stdout.buffer.write(clean(raw, int(sys.argv[1]) if len(sys.argv) > 1 else None).encode("utf-8", "replace"))
