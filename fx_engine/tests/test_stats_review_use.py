"""Review verdicts, the estimate of AI use, and whose transcripts count."""

from __future__ import annotations

import json
import os
import time

from fx_engine import agent_measure, agent_run_measured, ai_use_price, stats_check
from fx_engine.tests.test_stats_check import project, stamp  # noqa: F401 - the fixture
from fx_engine.tests.transcripts import write

HEAD, OTHER = "a" * 40, "b" * 40


def answer(model="claude-sonnet-5-6", text="", usage=None, ident="a1"):
    usage = usage or {"input_tokens": 1_000_000, "output_tokens": 0,
                      "cache_creation_input_tokens": 1_000_000,
                      "cache_creation": {"ephemeral_1h_input_tokens": 1_000_000}}
    return {"type": "assistant", "timestamp": stamp(900), "cwd": "/w/p",
            "message": {"id": ident, "model": model, "usage": usage,
                        "content": [{"type": "text", "text": text}]}}


def block(verdict, head, pr=7):
    told = json.dumps({"agent": "code-reviewer", "pr": pr, "verdict": verdict, "head_sha": head})
    return f"<!-- AGENT_OUTPUT -->\n```json\n{told}\n```\n<!-- /AGENT_OUTPUT -->"


def test_the_estimate_prices_each_kind_and_never_guesses(tmp_path):
    used = agent_measure.measure(str(write(tmp_path / "t.jsonl", [answer()])))["models"]
    assert ai_use_price.estimate(used) == (6.0, [])  # $2 input + $4 one-hour cache write
    for model in ("claude-next-9", "claude-haiku-5-5"):
        assert ai_use_price.estimate({model: {"input": 5}}) == (0.0, [model])
    # cache writes whose kind was not recorded cannot be priced
    assert ai_use_price.estimate({"claude-sonnet-5-6": {"cache_write": 5}})[1]


def test_a_review_counts_only_for_the_head_that_was_merged(project, capsys):  # noqa: F811
    db, _, check, merged = project
    folder = db.parent / "transcripts" / "s1" / "subagents"
    for name, pr, head in (("rev1", 7, HEAD), ("rev2", 8, OTHER)):
        path = write(folder / f"agent-{name}.jsonl",
                     [answer(text=block("pass", head, pr), ident=name)])
        assert agent_run_measured.record_stopped(name, str(path), "code-reviewer")
    merged.write_text(json.dumps([
        {"number": n, "createdAt": "2026-01-01T00:00:00Z", "mergedAt": stamp(10),
         "headRefOid": HEAD} for n in (7, 8)]))
    check(capsys)
    stats_check.main(["--transcripts", str(db.parent / "transcripts"),
                      "--merged-prs", str(merged)])
    said = capsys.readouterr().out
    assert "1 passed, 0 sent back" in said and "1 of 2 not measured" in said
    assert "review verdicts                right" in said
    assert f"{ai_use_price.WORDING} $12.00  (2 agents)" in said


def test_an_agent_that_worked_in_another_folder_is_left_out(tmp_path):
    write(tmp_path / "s" / "subagents" / "agent-x1.jsonl", [answer()])  # cwd /w/p
    others: list = []
    since = time.time() - 3600
    assert list(stats_check.read_truth(tmp_path, since, "/w/p", others)) == ["x1"]
    assert stats_check.read_truth(tmp_path, since, "/w-p", others) == {}
    assert others == ["agent-x1"]


def test_a_reread_cut_off_goes_to_the_back(tmp_path, monkeypatch):
    monkeypatch.setattr(agent_run_measured, "_pending_dir", lambda: tmp_path)
    for name, age in (("first", 500), ("second", 400)):
        note = tmp_path / f"{name}.settle"
        note.write_text(json.dumps({"transcript": "x"}))
        os.utime(note, (time.time() - age, time.time() - age))

    class CutOff(BaseException):
        pass

    def cut(*args):
        raise CutOff

    monkeypatch.setattr(agent_run_measured, "_settle", cut)
    try:
        agent_run_measured.settle_pending(limit=1)
    except CutOff:
        pass
    assert (tmp_path / "first.settle").stat().st_mtime > (tmp_path / "second.settle").stat().st_mtime


def test_the_new_lines_say_how_many_rows_they_left_out():
    review = {"pr": None, "head": None, "verdict": None}
    real = {name: {"review": review, "models": {}} for name in ("old1", "old2")}
    rows = {name: {"review": review, "models": {}, "end": 0} for name in real}
    lines = stats_check._reviews_and_use(real, {"rows": rows, "heads": {}}, {}, "")
    said = {line["number"]: line["detail"] for line in lines}
    for number in ("review verdicts", ai_use_price.WORDING):
        assert said[number] == "2 rows from before these were recorded left out"


def test_the_check_says_the_other_repositorys_merges_are_not_checked(monkeypatch):
    from fx_engine import _repo

    monkeypatch.setattr(_repo, "CODE_REPO", "o/code")
    monkeypatch.setattr(_repo, "DISCUSSION_REPO", "o/plans")
    assert stats_check._has_second_repository()
    monkeypatch.setattr(_repo, "DISCUSSION_REPO", "")
    assert not stats_check._has_second_repository()
