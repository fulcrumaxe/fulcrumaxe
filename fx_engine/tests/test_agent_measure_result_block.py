"""Which result block of an answer counts, and what looking for it costs."""

from __future__ import annotations

import json
import time

from fx_engine import agent_measure

HEAD, THEIRS = "a" * 40, "b" * 40


def block(verdict: str, pr: int, head: str, agent: str | None = None) -> str:
    who = {"agent": agent} if agent else {}
    body = json.dumps({**who, "verdict": verdict, "pr": pr, "head_sha": head})
    return f"<!-- AGENT_OUTPUT -->\n```json\n{body}\n```\n<!-- /AGENT_OUTPUT -->"


def said(*blocks: str) -> dict:
    return {"content": [{"type": "text", "text": "\nAnd:\n".join(blocks)}]}


def test_a_quoted_block_for_the_same_review_does_not_count_wherever_it_stands():
    own = block("needs-fix", 12, HEAD, "code-reviewer")
    theirs = block("pass", 12, HEAD, "security-reviewer")
    task = f"Review PR #12 at {HEAD}"
    for answer in (said(theirs, own), said(own, theirs)):
        assert agent_measure._envelope(answer, task, "code-reviewer")["verdict"] == "needs-fix"
    named = said(block("needs-fix", 12, HEAD, "fulcrumaxe:code-reviewer"), theirs)
    assert agent_measure._envelope(named, task, "code-reviewer")["verdict"] == "needs-fix"


def test_with_nothing_else_to_tell_them_apart_the_last_block_counts():
    quoted, own = block("pass", 12, HEAD), block("needs-fix", 12, HEAD)
    answer = said(quoted, own)  # no "agent" field
    assert agent_measure._envelope(answer, "Review PR #12", "code-reviewer")["verdict"] == "needs-fix"
    assert agent_measure._envelope(answer)["verdict"] == "needs-fix"  # no task either


def test_a_block_for_the_tasks_pr_beats_a_later_one_for_another():
    own, quoted = block("needs-fix", 12, HEAD), block("pass", 9, THEIRS)
    assert agent_measure._envelope(said(own, quoted), "Review PR #12")["pr"] == 12
    assert agent_measure._envelope(said(quoted, own), f"Review PR #12 at {HEAD}")["head"] == HEAD


def test_many_opening_marks_do_not_make_the_search_slow():
    text = "<!-- AGENT_OUTPUT -->\n" * 40_000 + block("pass", 1, HEAD)
    start = time.perf_counter()
    assert agent_measure._envelope({"content": [{"type": "text", "text": text}]})["pr"] == 1
    assert time.perf_counter() - start < 2
