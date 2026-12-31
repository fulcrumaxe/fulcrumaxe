#!/usr/bin/env python3
"""scripts/lib/planned_prs_correction.py — trusted `## Correction C<n>`
override extraction for scripts/post-merge-hook.sh.

WHY THIS EXISTS
----------------
scripts/lib/discussion-close-guard.sh's resolve_planned_prs() takes the
MAXIMUM of every anchored `planned_prs: N` line across the Discussion body
and its comments — a count can go up, never down, and any commenter can
raise it. That is correct for the common case (a stray low number must
never mask a real, higher declared count) but it cannot express "the PM
just corrected the plan to a LOWER number", and it lets an untrusted
comment participate in the resolution at all.

A correction written only in prose ("`planned_prs` rises by one") has no
line the guard can parse, so a comment meant to change the count used to do
nothing, silently.

WHAT COUNTS AS A CORRECTION (normative)
------------------------------------------------------------------------
A Discussion comment overrides `planned_prs` only when ALL of:

  1. Its first non-empty line is a heading `## Correction C<digits>` or
     `### Correction C<digits>`, optionally followed by more text on that
     same line.
  2. Its author's GitHub login is in the trust set (the bot account, the
     boss, `maintainer_allowlist`, and push/admin collaborators — see
     scripts/lib/external_intake_gate.py::resolve_trust_allowlist() and
     scripts/lib/pr_comment_trust.py::is_trusted_author(), neither of which
     is reimplemented here).
  3. It contains at least one line starting, at column 0, with
     `planned_prs:` followed by optional spaces and a non-negative
     integer. When a comment has more than one such line, the LAST one in
     that comment wins.

Among every qualifying comment, the one with the latest `createdAt` wins —
not "most recent value wins over the anchored line rule" like
resolve_planned_prs' body/comment maximum, but a real override that can
move the count in either direction, including to 0 (hold-open, D#2272).

A comment whose heading matches and whose author is trusted, but that
mentions "planned_prs" nowhere near an anchored line, produces no override
and a warning naming that comment's URL — this is what should have caught
a prose correction instead of silently doing nothing.

CLI
---
Reads a Discussion JSON object (the same shape
scripts/post-merge-hook.sh already fetches: `{"body": ..., "comments":
{"nodes": [{"body": ..., "author": {"login": ...} | null, "createdAt": ...,
"url": ...}, ...]}}`) from stdin, resolves the trust set via
resolve_trust_allowlist(), and prints exactly one JSON line to stdout:

    {"planned_prs": <int|null>, "comment_url": <str|null>, "warnings": [...],
     "hold": <str|null>, "comments_text": <trusted authors' comment bodies>}

Malformed input JSON exits non-zero with nothing on stdout. A trust-set
resolution failure is caught and treated as an empty trust set (fail
closed — nobody is trusted, so no override, same as the maximum rule) —
it never raises out of main().
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path
from typing import Any, Optional

# First non-empty line only — a heading buried later in the comment body
# does not qualify, it must be the correction's own opening line.
_CORRECTION_HEADING_RE = re.compile(r"^#{2,3}\s+Correction\s+C\d+\b", re.IGNORECASE)

# Anchored to column 0, same convention as discussion-close-guard.sh's
# resolve_planned_prs() — a mention of "planned_prs" in prose can't
# masquerade as the declared field. MULTILINE so re.findall walks every
# line in the comment body; the last match is what wins within one comment.
#
# Capped to at most 4 digits (CWE-190): a real
# planned_prs count is a handful of PRs, never close to bash's signed
# 64-bit range. Without this cap, `planned_prs: 18446744073709551617`
# parses fine here (Python ints don't overflow) and then wraps to 1 in
# discussion-close-guard.sh's `-eq`/`-ge` bash arithmetic — hitting the
# planned_prs==1 close branch — and `planned_prs: 9223372036854775808`
# wraps negative there, making `merged_count >= planned_prs` trivially
# true and closing regardless of actual merge count. A line with more
# than 4 digits simply fails to match this regex at all (see
# _PLANNED_PRS_OVERFLOW_RE below, used only to tell that case apart from
# "no anchored line at all" for the warning).
_MAX_PLANNED_PRS_DIGITS = 4
_PLANNED_PRS_LINE_RE = re.compile(
    r"^planned_prs:[ \t]*([0-9]{1," + str(_MAX_PLANNED_PRS_DIGITS) + r"})\s*$",
    re.MULTILINE,
)

# Same anchor, uncapped — used only to distinguish "an anchored line is
# present but its value overflows the digit cap" from "no anchored line at
# all" so the warning can say which one happened.
_PLANNED_PRS_OVERFLOW_RE = re.compile(r"^planned_prs:[ \t]*([0-9]+)\s*$", re.MULTILINE)
# Any such line, whatever follows: enough to hold on when its author is unchecked.
_PLANNED_PRS_ANY_LINE_RE = re.compile(r"^planned_prs:", re.MULTILINE)


_FENCE_OPEN_RE = re.compile(r"^(`{3,}|~{3,})")
_HEADING_C_NUMBER_RE = re.compile(r"Correction\s+C(\d+)", re.IGNORECASE)


def _live_text(body: str) -> str:
    """The comment with fenced code blocks and `>` quote lines removed. A fence
    closes only on a run of the SAME character at least as long as the opener,
    so a three-backtick line inside a four-backtick fence stays inside it."""
    out = []
    fence_char, fence_len = None, 0
    for line in (body or "").splitlines():
        stripped = line.strip()
        if fence_char is None:
            m = _FENCE_OPEN_RE.match(stripped)
            if m:
                fence_char, fence_len = m.group(1)[0], len(m.group(1))
                continue
            if stripped.startswith(">"):
                continue
            out.append(line)
        else:
            run = len(stripped) - len(stripped.lstrip(fence_char))
            if run >= fence_len and not stripped[run:].strip():
                fence_char, fence_len = None, 0
    return "\n".join(out)


def _first_nonempty_line(text: str) -> str:
    for line in (text or "").splitlines():
        if line.strip():
            return line
    return ""


def _extract_login(author: Any) -> Optional[str]:
    if isinstance(author, dict):
        login = author.get("login")
        return login if isinstance(login, str) else None
    if isinstance(author, str):
        return author
    return None


def resolve_correction_override(comments: Any, trust_set: Any) -> dict:
    """The core, dependency-free extraction — takes the comment list and an
    already-resolved trust set as plain arguments so it is trivially unit
    testable without touching GitHub or the trust resolver.

    comments: iterable of dicts, each shaped like a GraphQL comment node:
      {"body": str, "author": {"login": str} | str | None,
       "createdAt": str, "url": str}. Any missing/malformed field is
      treated as absent rather than raising.
    trust_set: iterable of trusted GitHub logins (case-insensitive compare,
      matching scripts/lib/pr_comment_trust.py::is_trusted_author).

    Returns {"planned_prs": int|None, "comment_url": str|None,
             "warnings": [str, ...], "hold": str|None}. "hold" says why the
    Discussion must not be closed: the newest trusted correction that speaks of
    planned_prs cannot be read, so an older value would stay in force.
    """
    warnings: list[str] = []
    # (createdAt, C-number, value, url): latest createdAt wins, the higher
    # C-number breaks a tie.
    best: Optional[tuple[str, int, int, str]] = None
    unreadable: Optional[tuple[str, int, str]] = None

    normalized_trust = {
        entry.casefold() for entry in (trust_set or []) if isinstance(entry, str) and entry
    }

    for comment in comments or []:
        if not isinstance(comment, dict):
            continue
        body = comment.get("body") or ""
        author_login = _extract_login(comment.get("author"))
        created_at = comment.get("createdAt") or ""
        url = comment.get("url") or ""

        first_line = _first_nonempty_line(body)
        if not _CORRECTION_HEADING_RE.match(first_line):
            # Not headed as a correction at all — including a comment that
            # merely CONTAINS an anchored planned_prs line without the
            # heading. That case stays governed by resolve_planned_prs'
            # existing maximum rule in the bash guard, unchanged.
            continue

        if not author_login or author_login.casefold() not in normalized_trust:
            # A correction-shaped comment from an untrusted account never
            # overrides anything, in either direction, and is not worth a
            # warning — it is exactly the kind of comment the maximum rule
            # already ignores.
            continue

        # Fenced blocks and `>` quotes never carry the declared value.
        live_body = _live_text(body)
        matches = _PLANNED_PRS_LINE_RE.findall(live_body)
        numbered = _HEADING_C_NUMBER_RE.search(first_line)
        c_number = int(numbered.group(1)) if numbered else 0
        if len(set(matches)) != 1 and "planned_prs" in body.lower():
            if unreadable is None or (created_at, c_number) > unreadable[:2]:
                unreadable = (created_at, c_number, url)
        if len(set(matches)) > 1:
            # Two different anchored values in one comment: a closer must hold
            # on doubt, never pick one.
            warnings.append(
                f"trusted Correction comment has conflicting anchored planned_prs "
                f"values {sorted(set(matches), key=int)} — ignored, falls back "
                f"to the maximum rule: {url}"
            )
            continue
        if not matches:
            if _PLANNED_PRS_OVERFLOW_RE.search(live_body):
                warnings.append(
                    f"trusted Correction comment's planned_prs value has more "
                    f"than {_MAX_PLANNED_PRS_DIGITS} digits — ignored, falls "
                    f"back to the maximum rule: {url}"
                )
            elif "planned_prs" in body.lower():
                warnings.append(
                    f"trusted Correction comment mentions planned_prs but has no "
                    f"anchored 'planned_prs: <int>' line — ignored: {url}"
                )
            continue

        raw_value = matches[-1]
        if len(raw_value) > _MAX_PLANNED_PRS_DIGITS:
            # Unreachable today — _PLANNED_PRS_LINE_RE above already caps
            # captured digits to _MAX_PLANNED_PRS_DIGITS. Kept as defense in
            # depth (cap the digit count at both the
            # regex and here) so a future loosening of that regex, or a
            # different caller of this function, still can't smuggle an
            # oversized value into int().
            warnings.append(
                f"trusted Correction comment's planned_prs value has more "
                f"than {_MAX_PLANNED_PRS_DIGITS} digits — ignored, falls "
                f"back to the maximum rule: {url}"
            )
            continue

        value = int(raw_value)
        if best is None or (created_at, c_number) > (best[0], best[1]):
            best = (created_at, c_number, value, url)

    hold = None
    if unreadable and (best is None or unreadable[:2] > best[:2]):
        hold = f"the newest Correction comment on planned_prs cannot be read: {unreadable[2]}"
    return {"planned_prs": best[2] if best else None, "comment_url": best[3] if best else None,
            "warnings": warnings, "hold": hold}


def _extract_comments(data: dict) -> list:
    comments = data.get("comments")
    if isinstance(comments, dict):
        nodes = comments.get("nodes")
        return nodes if isinstance(nodes, list) else []
    if isinstance(comments, list):
        return comments
    return []


def _default_resolve_trust_allowlist():
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from external_intake_gate import resolve_trust_allowlist  # noqa: PLC0415

    return resolve_trust_allowlist()


def _resolve_trust(resolver=None) -> tuple[set, bool]:
    """Fail closed: any exception here (a broken collaborators fetch, a
    missing config, an import error) yields an empty trust set rather than
    propagating — an override can only ever be withheld by that, never
    granted, so falling back to resolve_planned_prs' maximum rule is always
    safe.

    resolver: optional callable returning (allowlist, status), same shape as
    external_intake_gate.resolve_trust_allowlist(). Defaults to that real
    function. Tests pass a resolver that raises, to exercise the fail-closed
    path without needing a live GitHub collaborators fetch to fail.
    """
    try:
        allowlist, status = (resolver or _default_resolve_trust_allowlist)()
        return set(allowlist or []), status != "undetermined"
    except Exception as exc:  # noqa: BLE001 — fail closed, never crash the CLI
        sys.stderr.write(
            f"[planned_prs_correction] trust-set resolution failed ({exc}) — "
            "fail closed, no correction override\n"
        )
        return set(), False


def _resolve_trust_set(resolver=None) -> set:
    return _resolve_trust(resolver)[0]


def judge(comments: list, trust_set: set, known: bool) -> dict:
    """What the hub needs: the override, why to hold, and the comment text a
    planned_prs line may count from (trusted authors only). With the trust list
    unreadable (*known* false), a correction or planned_prs line from someone
    who could not be checked holds the close."""
    result = resolve_correction_override(comments, trust_set)
    trusted = {t.casefold() for t in trust_set if isinstance(t, str) and t}
    text, unchecked = [], []
    for comment in comments:
        if not isinstance(comment, dict):
            continue
        body = comment.get("body") or ""
        login = _extract_login(comment.get("author"))
        if login and login.casefold() in trusted:
            text.append(body)
        elif (_CORRECTION_HEADING_RE.match(_first_nonempty_line(body))
              or _PLANNED_PRS_ANY_LINE_RE.search(body)):  # words after it too
            unchecked.append(comment.get("url") or "a comment")
    if unchecked and not known:
        result["hold"] = ("the trust list could not be read, so the author of a planned_prs "
                          f"statement could not be checked: {unchecked[-1]}")
    result["comments_text"] = "\n".join(text)
    return result


def main(argv: Optional[list] = None) -> int:
    raw = sys.stdin.read()
    try:
        data = json.loads(raw)
    except (json.JSONDecodeError, TypeError, ValueError):
        sys.stderr.write("[planned_prs_correction] malformed input JSON on stdin\n")
        return 1

    if not isinstance(data, dict):
        sys.stderr.write("[planned_prs_correction] malformed input JSON on stdin (not an object)\n")
        return 1

    comments = _extract_comments(data)
    trust_set, known = _resolve_trust()
    result = judge(comments, trust_set, known)
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
