"""Acceptance suite for D#21 — a SPEC_READY Discussion with no declared file
list is not spawnable.

``extract_file_list()`` (fx_engine/spec_file_list.py) already answers "did the
Spec name any files" — via ``acceptance_files`` frontmatter or ```` ```lang
path ```` code-block headers. A SPEC_READY Discussion that yields zero files
from it is reported as blocked, the same way ``partition_spec_ready`` already
reports an unresolved BLOCKED-BY: never silently dropped, always with a
reason.

This says nothing about how epics are marked or split (TYPE:EPIC vs child
Discussions) — that is undecided and out of scope here. An epic today is just
a SPEC_READY Discussion with no file list, and this gate blocks it for
exactly that reason, not because anything inspected an epic marker.

Lives in its own file (rather than folded into test_discussion_status.py)
because the D#21 Spec's own "Real-world verification" section names this path
literally: ``pytest fx_engine/tests/test_blocked_by_file_scope.py
fx_engine/tests/test_blocked_by_planes.py -q``.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from fx_engine.blocked_by import (  # noqa: E402
    NO_FILE_LIST_REASON,
    BlockerResolver,
    partition_spec_ready,
)


def status_line(*, blocked=None, status="SPEC_READY"):
    b = f"BLOCKED-BY:{blocked}" if blocked else ""
    parts = [f"STATUS:{status}", b, "SINCE:2026-07-28T06:30:00Z"]
    return "<!-- " + " ".join(p for p in parts if p) + " -->"


def fetcher(pr_states=None, disc_bodies=None, counter=None):
    """Build a mock fetcher; no live API call anywhere in this suite."""

    def _f(pr_numbers, discussion_numbers):
        if counter is not None:
            counter.append((tuple(pr_numbers), tuple(discussion_numbers)))
        return {
            "pr": {n: (pr_states or {})[n] for n in pr_numbers if n in (pr_states or {})},
            "discussion": {
                n: (disc_bodies or {})[n] for n in discussion_numbers if n in (disc_bodies or {})
            },
        }

    return _f


# ---------------------------------------------------------------------------
# Criterion 2 — the reason string is pinned verbatim, so tools can grep it.
# ---------------------------------------------------------------------------


def test_no_file_list_blocks_with_exact_reason():
    body = status_line() + "\n\nAn epic-shaped Spec with prose but no files.\n"
    discussions = [{"number": 2, "title": "epic", "body": body}]
    ready, blocked = partition_spec_ready(discussions, resolver=BlockerResolver(fetcher=fetcher()))
    assert ready == []
    assert dict(blocked)[2] == NO_FILE_LIST_REASON
    assert NO_FILE_LIST_REASON == (
        "no file scope — Spec declares no acceptance_files or file-headed "
        "code blocks; not spawnable as one task"
    )


def test_no_file_list_is_reported_never_silently_dropped():
    """Same shape as the BLOCKED-BY fail-closed tests: absence must surface as
    a reason, not vanish from both `ready` and `blocked`."""
    discussions = [{"number": 2, "title": "epic", "body": status_line()}]
    ready, blocked = partition_spec_ready(discussions, resolver=BlockerResolver(fetcher=fetcher()))
    numbers_seen = {d["number"] for d in ready} | {n for n, _ in blocked}
    assert numbers_seen == {2}
    assert ready == []


# ---------------------------------------------------------------------------
# A declared file list — either discovery strategy — keeps the Discussion on
# the ordinary BLOCKED-BY path, unaffected by the D#21 gate.
# ---------------------------------------------------------------------------


def test_file_list_present_via_code_block_header_stays_ready():
    body = status_line() + "\n\n```py acceptance/placeholder.py\n```\n"
    discussions = [{"number": 5, "title": "has files", "body": body}]
    ready, blocked = partition_spec_ready(discussions, resolver=BlockerResolver(fetcher=fetcher()))
    assert blocked == []
    assert [d["number"] for d in ready] == [5]


def test_file_list_present_via_acceptance_files_frontmatter_stays_ready():
    body = (
        status_line()
        + '\n\n---\nacceptance_files: ["src/foo.py", "src/bar.py"]\n---\n\nSpec prose.\n'
    )
    discussions = [{"number": 7, "title": "frontmatter", "body": body}]
    ready, blocked = partition_spec_ready(discussions, resolver=BlockerResolver(fetcher=fetcher()))
    assert blocked == []
    assert [d["number"] for d in ready] == [7]


# ---------------------------------------------------------------------------
# Criterion 3 — BLOCKED-BY an open ref AND zero files reports BOTH reasons,
# joined the way format_reasons joins them now. Zero-file Discussions are NOT
# excluded from BLOCKED-BY resolution (that was the fix-round defect): their
# refs still join the batched fetch.
# ---------------------------------------------------------------------------


def test_no_file_list_and_unresolved_blocked_by_combine_both_reasons():
    """A Discussion missing a file list AND carrying an unresolved BLOCKED-BY
    ref reports both reasons — the file-scope gate must not short-circuit
    BLOCKED-BY resolution."""
    body = status_line(blocked="#1691") + "\n\nNo files here.\n"
    discussions = [{"number": 2, "title": "epic", "body": body}]
    ready, blocked = partition_spec_ready(
        discussions, resolver=BlockerResolver(fetcher=fetcher(pr_states={1691: "OPEN"}))
    )
    assert ready == []
    reason = dict(blocked)[2]
    assert "#1691" in reason
    assert "OPEN" in reason
    assert NO_FILE_LIST_REASON in reason


def test_no_file_list_with_cleared_blocked_by_reports_file_scope_only():
    """If the BLOCKED-BY ref clears (e.g. the PR merged) but the file list is
    still empty, only the file-scope reason is reported — no stray empty ref
    segment from the cleared BLOCKED-BY."""
    body = status_line(blocked="#1691") + "\n\nNo files here.\n"
    discussions = [{"number": 2, "title": "epic", "body": body}]
    ready, blocked = partition_spec_ready(
        discussions, resolver=BlockerResolver(fetcher=fetcher(pr_states={1691: "MERGED"}))
    )
    assert ready == []
    assert dict(blocked)[2] == NO_FILE_LIST_REASON


# ---------------------------------------------------------------------------
# Criterion 5 — the resolver is called once for the whole batch, not more,
# whether or not any candidate also fails the file-scope check.
# ---------------------------------------------------------------------------


def test_resolver_called_once_for_a_mixed_batch():
    calls = []
    discussions = [
        # zero files, unresolved ref — must still join the batched fetch
        {"number": 2, "title": "epic", "body": status_line(blocked="#1691") + "\n\nNo files.\n"},
        # zero files, no BLOCKED-BY at all — contributes no ref, still counted
        {"number": 3, "title": "epic2", "body": status_line() + "\n\nNo files either.\n"},
        # has files, unresolved ref
        {
            "number": 5,
            "title": "has files",
            "body": status_line(blocked="#1750") + "\n\n```py x.py\n```\n",
        },
    ]
    r = BlockerResolver(fetcher=fetcher(pr_states={1691: "OPEN", 1750: "OPEN"}, counter=calls))
    ready, blocked = partition_spec_ready(discussions, resolver=r)
    assert ready == []
    assert len(calls) == 1, f"expected exactly one batched fetch, got {len(calls)}"
    assert dict(blocked)[2] != NO_FILE_LIST_REASON  # combined with the #1691 reason
    assert NO_FILE_LIST_REASON in dict(blocked)[2]
    assert dict(blocked)[3] == NO_FILE_LIST_REASON
    assert NO_FILE_LIST_REASON not in dict(blocked)[5]


def test_no_blocked_by_and_no_file_list_costs_no_network_call():
    """A Discussion with neither a BLOCKED-BY ref nor a file list still costs
    zero network calls — there is nothing to resolve."""
    calls = []
    discussions = [{"number": 2, "title": "epic", "body": status_line()}]
    r = BlockerResolver(fetcher=fetcher(counter=calls))
    ready, blocked = partition_spec_ready(discussions, resolver=r)
    assert ready == []
    assert dict(blocked)[2] == NO_FILE_LIST_REASON
    assert calls == []
