"""Which result block of an answer counts, and what looking for it costs."""

from __future__ import annotations

import json
import time

from fx_engine import agent_measure

HEAD, THEIRS = "a" * 40, "b" * 40


def block(verdict: str, pr: int, head: str) -> str:
    body = json.dumps({"verdict": verdict, "pr": pr, "head_sha": head})
    return f"<!-- AGENT_OUTPUT -->\n```json\n{body}\n```\n<!-- /AGENT_OUTPUT -->"


def test_the_agents_own_block_counts_not_one_it_quotes_after_it():
    own, quoted = block("needs-fix", 12, HEAD), block("pass", 9, THEIRS)
    answer = {"content": [{"type": "text", "text": f"{own}\nThe builder said:\n{quoted}"}]}
    assert agent_measure._envelope(answer, "Review PR #12")["pr"] == 12
    assert agent_measure._envelope(answer)["verdict"] == "needs-fix"
    # The task names what was quoted first: the one for this PR still counts.
    turned = {"content": [{"type": "text", "text": f"{quoted}\n{own}"}]}
    assert agent_measure._envelope(turned, f"Review PR #12 at {HEAD}")["head"] == HEAD


def test_many_opening_marks_do_not_make_the_search_slow():
    text = "<!-- AGENT_OUTPUT -->\n" * 40_000 + block("pass", 1, HEAD)
    start = time.perf_counter()
    assert agent_measure._envelope({"content": [{"type": "text", "text": text}]})["pr"] == 1
    assert time.perf_counter() - start < 2
