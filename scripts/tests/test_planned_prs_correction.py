"""scripts/tests/test_planned_prs_correction.py

Tests scripts/lib/planned_prs_correction.py: the post-merge hook closing a
Discussion early (or late) when a `planned_prs` correction is stated in prose
rather than in the anchored, machine-readable form
scripts/lib/discussion-close-guard.sh parses.

resolve_correction_override() is the pure extraction: given a comment list
and an already-resolved trust set, it decides which (if any) `## Correction
C<n>` / `### Correction C<n>` comment overrides planned_prs, in either
direction, per the normative format:
  1. first non-empty line of the comment is a `##`/`###` "Correction C<n>"
     heading;
  2. the comment's author is in the trust set;
  3. the comment has at least one column-0 `planned_prs: <int>` line (the
     last one in that comment wins);
  4. among every qualifying comment, the one with the latest createdAt wins.

main() is the CLI: reads a Discussion JSON object (the same shape
scripts/post-merge-hook.sh already fetches) from stdin, resolves the trust
set via external_intake_gate.resolve_trust_allowlist(), and prints one JSON
line: {"planned_prs": <int|null>, "comment_url": <str|null>, "warnings": [...]}.
"""
from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
SCRIPT_PATH = REPO_ROOT / "scripts" / "lib" / "planned_prs_correction.py"  # lib/planned_prs_correction.py

sys.path.insert(0, str(REPO_ROOT / "scripts" / "lib"))
import planned_prs_correction as ppc  # noqa: E402


def _comment(body, login=None, created_at="2026-01-01T00:00:00Z", url="https://example.invalid/c1"):
    return {
        "body": body,
        "author": {"login": login} if login is not None else None,
        "createdAt": created_at,
        "url": url,
    }


TRUSTED = {"the-pm", "the-bot"}


# ── (a) latest trusted qualifying correction wins, by createdAt ──────────────
def test_latest_trusted_correction_wins_by_created_at():
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 7\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/c1",
        ),
        _comment(
            "## Correction C2\nplanned_prs: 4\n",
            login="the-pm",
            created_at="2026-02-24T21:00:00Z",
            url="https://example.invalid/c2",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 4
    assert result["comment_url"] == "https://example.invalid/c2"

    # Order in the input must not matter — createdAt decides, not position.
    reversed_result = ppc.resolve_correction_override(list(reversed(comments)), TRUSTED)
    assert reversed_result["planned_prs"] == 4


# ── (b) correction by an untrusted login is ignored, even as the latest ─────
def test_untrusted_author_is_ignored_even_when_latest():
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 7\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
        _comment(
            "## Correction C2\nplanned_prs: 1\n",
            login="random-passerby",
            created_at="2026-02-24T22:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 7
    assert result["warnings"] == []


# ── (c) anchored line present but no "## Correction C<n>" heading ───────────
def test_anchored_line_without_correction_heading_gives_no_override():
    comments = [
        _comment(
            "Just a status update.\nplanned_prs: 9\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert result["comment_url"] is None


# ── (d) a "### Correction C3" (3-hash) heading qualifies ────────────────────
def test_three_hash_correction_heading_qualifies():
    comments = [
        _comment(
            "### Correction C3\nplanned_prs: 2\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/c3",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 2
    assert result["comment_url"] == "https://example.invalid/c3"


# ── (e) trusted correction mentions planned_prs with no anchored line ───────
# A correction that deliberately carries no anchored line,
# "so the count can't be" changed by it — that must keep NOT changing the
# count, but this specific case (heading present, trusted, prose mention, no
# anchor) should also produce a warning naming the comment's URL, unlike a
# correction that never mentions planned_prs at all.
def test_prose_only_mention_gives_no_override_but_warns_with_url():
    comments = [
        _comment(
            "## Correction C1\nplanned_prs rises from 6 to 7, see the thread above.\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/prose-c1",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert len(result["warnings"]) == 1
    assert "https://example.invalid/prose-c1" in result["warnings"][0]


def test_correction_with_no_planned_prs_mention_at_all_gives_no_warning():
    # A trusted correction heading that doesn't touch
    # planned_prs at all. Nothing to flag — must not warn on every trusted
    # correction, only on the ones that mention the field without anchoring it.
    comments = [
        _comment(
            "## Correction C4\nUnrelated scope clarification, nothing about the PR count.\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert result["warnings"] == []


def test_two_distinct_anchored_values_in_one_comment_warn_and_are_ignored():
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 3\nplanned_prs: 5\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/conflict",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert len(result["warnings"]) == 1 and "conflicting" in result["warnings"][0]


def test_the_same_anchored_value_twice_is_fine():
    comments = [_comment("## Correction C1\nplanned_prs: 5\nplanned_prs: 5\n", login="the-pm")]
    assert ppc.resolve_correction_override(comments, TRUSTED)["planned_prs"] == 5


def test_heading_must_be_first_nonempty_line():
    comments = [
        _comment(
            "Some preamble text.\n## Correction C1\nplanned_prs: 5\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None


def test_override_can_be_zero_hold_open():
    # planned_prs: 0 means "hold open" — the extraction
    # layer must not treat 0 as falsy/absent.
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 0\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 0


# ── (h) CWE-190: values above the 4-digit cap are ignored, with a warning ──
# Unbounded here, either value parses
# fine as a Python int but then wraps once it reaches
# discussion-close-guard.sh's bash -eq/-ge arithmetic.
def test_correction_value_over_digit_cap_is_ignored_and_warns():
    # 18446744073709551617 wraps to 1 in signed 64-bit bash arithmetic,
    # which would incorrectly hit the planned_prs==1 close branch.
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 18446744073709551617\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/overflow-c1",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert len(result["warnings"]) == 1
    assert "https://example.invalid/overflow-c1" in result["warnings"][0]


def test_correction_value_negative_wrap_is_ignored_and_warns():
    # 2^63 wraps to INT64_MIN (negative) in signed 64-bit bash arithmetic,
    # which would make merged_count >= planned_prs trivially true and close
    # regardless of the actual recorded merge count.
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 9223372036854775808\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/overflow-c2",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert len(result["warnings"]) == 1
    assert "https://example.invalid/overflow-c2" in result["warnings"][0]


def test_correction_value_at_digit_cap_boundary_is_accepted():
    # Exactly 4 digits — the cap is inclusive.
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 9999\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 9999


def test_correction_value_five_digits_is_rejected():
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 10000\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
            url="https://example.invalid/five-digits",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] is None
    assert len(result["warnings"]) == 1


def test_valid_anchored_line_wins_even_when_a_later_one_is_over_cap():
    # an over-cap line later in the comment must not blank out the valid value.
    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 5\nplanned_prs: 18446744073709551617\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    result = ppc.resolve_correction_override(comments, TRUSTED)
    assert result["planned_prs"] == 5


# ── (f) malformed input JSON: CLI exits non-zero, nothing on stdout ─────────
def test_cli_malformed_json_exits_nonzero_with_empty_stdout():
    proc = subprocess.run(
        [sys.executable, str(SCRIPT_PATH)],
        input="not json at all {{{",
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert proc.returncode != 0
    assert proc.stdout == ""


def test_cli_non_object_json_exits_nonzero_with_empty_stdout():
    proc = subprocess.run(
        [sys.executable, str(SCRIPT_PATH)],
        input="[1, 2, 3]",
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert proc.returncode != 0
    assert proc.stdout == ""


# ── (g) trust-set resolution failure -> no override, not an exception ───────
def test_trust_set_resolution_failure_fails_closed_not_exception():
    def _boom():
        raise RuntimeError("collaborators fetch exploded")

    # Must not raise.
    trust_set = ppc._resolve_trust_set(resolver=_boom)
    assert trust_set == set()

    comments = [
        _comment(
            "## Correction C1\nplanned_prs: 3\n",
            login="the-pm",
            created_at="2026-02-24T20:00:00Z",
        ),
    ]
    # With an empty (fail-closed) trust set, the correction cannot qualify —
    # no override, same outcome as the maximum rule taking over downstream.
    result = ppc.resolve_correction_override(comments, trust_set)
    assert result["planned_prs"] is None


def test_cli_full_roundtrip_valid_input():
    disc_data = {
        "id": "D_kwDOtest",
        "body": "planned_prs: 2\n",
        "comments": {
            "nodes": [
                _comment(
                    "## Correction C1\nplanned_prs: 5\n",
                    login="the-bot",
                    created_at="2026-02-24T20:00:00Z",
                    url="https://example.invalid/roundtrip",
                ),
            ]
        },
    }
    proc = subprocess.run(
        [sys.executable, str(SCRIPT_PATH)],
        input=json.dumps(disc_data),
        capture_output=True,
        text=True,
        timeout=30,
    )
    assert proc.returncode == 0
    out = json.loads(proc.stdout.strip())
    assert "planned_prs" in out
    assert "comment_url" in out
    assert "warnings" in out


# ── quotes, fences and the tie-break ──────────────────────────────────────────
def _corr(body, created_at="2026-03-26T00:00:00Z", url="https://example.invalid/x", login="the-pm"):
    return _comment(body, login=login, created_at=created_at, url=url)


def test_quoted_and_fenced_anchored_lines_give_no_value():
    for body in (
        "## Correction C4\n\n> planned_prs: 99\n",
        "## Correction C4\n\n```\nplanned_prs: 99\n```\n",
        "## Correction C4\n\n~~~\nplanned_prs: 99\n~~~\n",
    ):
        out = ppc.resolve_correction_override([_corr(body)], TRUSTED)
        assert out["planned_prs"] is None, body


def test_fence_closes_only_on_same_char_and_at_least_the_opening_length():
    # a three-backtick line inside a four-backtick fence does not close it
    body = "## Correction C4\n\n````\n```\nplanned_prs: 99\n````\n"
    assert ppc.resolve_correction_override([_corr(body)], TRUSTED)["planned_prs"] is None
    # a tilde line does not close a backtick fence
    body = "## Correction C4\n\n```\n~~~\nplanned_prs: 99\n```\n"
    assert ppc.resolve_correction_override([_corr(body)], TRUSTED)["planned_prs"] is None
    # once really closed, a later anchored line counts
    body = "## Correction C4\n\n````\n```\n````\nplanned_prs: 7\n"
    assert ppc.resolve_correction_override([_corr(body)], TRUSTED)["planned_prs"] == 7


def test_fenced_over_cap_line_does_not_raise_the_digit_warning():
    body = "## Correction C4\n\n```\nplanned_prs: 18446744073709551617\n```\n"
    out = ppc.resolve_correction_override([_corr(body)], TRUSTED)
    assert out["planned_prs"] is None
    assert not any("digits" in w for w in out["warnings"])


def test_higher_c_number_breaks_a_created_at_tie():
    a = _corr("## Correction C2\nplanned_prs: 7\n", created_at="2026-03-24T10:00:00Z")
    b = _corr("## Correction C3\nplanned_prs: 9\n", created_at="2026-03-24T10:00:00Z")
    assert ppc.resolve_correction_override([b, a], TRUSTED)["planned_prs"] == 9
    assert ppc.resolve_correction_override([a, b], TRUSTED)["planned_prs"] == 9


# C1 is a Correction (4); the next comment has an anchored 9 under another
# heading and does NOT count; C3 restates 9 in prose and does NOT count.
_C1 = _corr("## Correction C1 (PM): all items\n\nplanned_prs: 4\n",
            created_at="2026-03-10T12:00:00Z")
_C2 = _corr("## Scope note\n\nThis comment is a numbered correction (C2).\n\nplanned_prs: 9\n",
            created_at="2026-03-24T13:00:00Z")
_C3 = _corr("## Correction C3 (PM): a table\n\nNothing else in C2 changes. `planned_prs: 9` stands.\n",
            created_at="2026-03-24T14:00:00Z")
_C4 = _corr("## Correction C4 (PM): the count\n\nplanned_prs: 9\n",
            created_at="2026-03-25T09:00:00Z", url="https://example.invalid/c4")


def test_without_c4_the_first_correction_governs():
    out = ppc.resolve_correction_override([_C1, _C2, _C3], TRUSTED)
    assert out["planned_prs"] == 4
    assert out["comment_url"] != "https://example.invalid/c4"


def test_with_c4_the_latest_governs_in_any_order():
    for order in ([_C1, _C2, _C3, _C4], [_C4, _C3, _C2, _C1]):
        out = ppc.resolve_correction_override(order, TRUSTED)
        assert out["planned_prs"] == 9
        assert out["comment_url"] == "https://example.invalid/c4"


def test_a_newer_unreadable_correction_holds_and_names_the_comment():
    held = ppc.resolve_correction_override([_C1, _C2, _C3], TRUSTED)["hold"]
    assert held and held.endswith(_C3["url"])
    assert ppc.resolve_correction_override([_C1, _C2, _C3, _C4], TRUSTED)["hold"] is None


def test_planned_prs_lines_count_only_from_trusted_authors():
    mine = _comment("## Scope\nplanned_prs: 3\n", login="the-bot")
    theirs = _comment("planned_prs: 1\n", login="outsider")
    out = ppc.judge([mine, theirs], {"the-bot"}, True)
    assert out["comments_text"] == mine["body"]
    assert out["hold"] is None


def test_an_unreadable_trust_list_holds_on_what_could_not_be_checked():
    correction = _comment("## Correction C1\nplanned_prs: 9\n", login="a-maintainer")
    out = ppc.judge([correction], {"the-bot"}, False)
    assert "could not be checked" in out["hold"]
    assert ppc.judge([_comment("no count here", login="x")], {"the-bot"}, False)["hold"] is None


def test_an_unchecked_planned_prs_line_with_words_after_the_number_holds():
    line = _comment("planned_prs: 9 (was 4)\n", login="a-maintainer")
    assert "could not be checked" in ppc.judge([line], {"the-bot"}, False)["hold"]


def test_a_trusted_correction_in_prose_only_holds_with_no_older_value():
    prose = _comment("## Correction C1\nplanned_prs rises from 6 to 7.\n", login="the-pm")
    assert "cannot be read" in ppc.resolve_correction_override([prose], TRUSTED)["hold"]
