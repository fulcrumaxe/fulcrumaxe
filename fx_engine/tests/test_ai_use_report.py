"""A Discussion's estimated AI use never counts a missing measurement as nothing."""

from __future__ import annotations

import json

import pytest

from fx_engine import ai_use_price, ai_use_report

duckdb = pytest.importorskip("duckdb")

# $2 of input at list price.
SONNET = {"claude-sonnet-5-6": {"input": 1_000_000, "cache_write_5m": 0, "cache_write_1h": 0}}


def store(*rows):
    conn = duckdb.connect()
    conn.execute("CREATE TABLE agent_run (role TEXT, discussion INTEGER, model_usage TEXT)")
    for role, discussion, usage in rows:
        conn.execute("INSERT INTO agent_run VALUES (?, ?, ?)",
                     [role, discussion, usage and json.dumps(usage)])
    return conn


def test_every_agent_measured_gives_a_total():
    found = ai_use_report.estimates(store(("executor", 4, SONNET), ("executor", 4, SONNET),
                                          ("executor", 5, SONNET)), 4)
    assert ai_use_report.total(found) == pytest.approx(4.0)
    said = ai_use_report.comment(found, 4)
    assert ai_use_price.WORDING in said and "| executor | 2 | $4.00 |" in said
    assert "not measured" not in said


def test_a_missing_or_unpriced_agent_is_said_and_gives_no_total():
    found = ai_use_report.estimates(store(("executor", 4, SONNET), ("code-reviewer", 4, None),
                                          ("executor", 4, {"claude-next-9": {"input": 5}})), 4)
    assert ai_use_report.total(found) is None
    said = ai_use_report.comment(found, 4)
    assert "| code-reviewer | 1 | not measured |" in said
    assert "2 of 3 agents not measured" in said


def test_nothing_measured_gives_no_comment_and_no_total():
    for found in ([], ai_use_report.estimates(store(("executor", 4, None)), 4)):
        assert ai_use_report.total(found) is None
        assert ai_use_report.comment(found, 4) == ""
