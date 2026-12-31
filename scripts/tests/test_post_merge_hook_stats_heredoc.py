"""scripts/tests/test_post_merge_hook_stats_heredoc.py

Proves the fix in scripts/post-merge-hook.sh: the stats batch-write
heredoc (opener `python3 - <<PYEOF`, closed at its own `PYEOF`) used to be
UNQUOTED. Bash therefore expanded the heredoc body before handing it to
python3's stdin — the literal backtick comment on that block
(`` `by-discussion` ``) ran as a failed command substitution on every merge
("by-discussion: command not found"), and nine shell values were spliced
directly into Python string literals (`pr = "$PR"`, `disc_tag = "$DISC_TAG"`,
...). Any of those values containing a `"`, a backslash, or a newline broke
the generated Python source or altered the recorded value (CWE-94).

The fix quotes the heredoc delimiter (`<<'PYEOF'`) and passes every value
through the environment via an `_PMH_*`-prefixed env prefix on the opener
line, exactly like the sibling `:1003` `CONFLICT_SCORE` block already does.
A quoted heredoc body undergoes NO shell expansion at all, so nothing in it
can execute regardless of what a value contains.

This file extracts the live heredoc block out of the *current*
scripts/post-merge-hook.sh at test time (not a pasted copy — see
`_extract_block`), stubs out `stats_writer.record_many` and
`stats.batch_attempt.mark_batch_attempt` under a `tmp_path` fake `fx_engine/`
tree, and runs the extracted block through a real `bash` subprocess with a
minimal, explicit environment (never `os.environ` itself, so
`AUTONOMOUS_TEAM_STATE_DIR` and friends can never leak in and the live state
dir is never touched).

Reproduced against origin/main's pre-fix hook (commit 273a3ed) as part of
writing this file, by pointing `_POST_MERGE_HOOK_TEST_SCRIPT_PATH` at a copy
of that commit's scripts/post-merge-hook.sh — see the PR body for the exact
command and output. `test_hostile_values_stored_verbatim_and_inert` (case a)
fails against it: stderr contains `by-discussion: command not found`, and
the hostile PR value breaks the Python string literal it's spliced into
(non-verbatim / a `Traceback`), so the byte-for-byte tag assertions fail too.
"""
from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]

#: Test-only override so the pre-fix reproduction above never has to touch
#: the real, committed file (no uncommitted revert of a gate-path script).
SCRIPT_PATH = Path(
    os.environ.get(
        "_POST_MERGE_HOOK_TEST_SCRIPT_PATH",
        str(REPO_ROOT / "scripts" / "post-merge-hook.sh"),
    )
)

_OPENER_MARKER = "python3 - <<"
_CLOSER_MARKER = "PYEOF"
_COMMENT_MARKER = "Emit metrics via a single record_many"


def _extract_block(script_text: str) -> str:
    """Return the stats batch-write heredoc, opener line through its closing
    PYEOF, both inclusive — the same range the Spec's BLOCK awk selects,
    plus the opener line itself so the env-prefix handoff is exercised."""
    lines = script_text.split("\n")
    seen_comment = False
    start = None
    for i, line in enumerate(lines):
        if _COMMENT_MARKER in line:
            seen_comment = True
            continue
        if seen_comment and _OPENER_MARKER in line:
            start = i
            break
    if start is None:
        raise AssertionError(
            f"could not locate the stats batch-write heredoc opener in {SCRIPT_PATH}"
        )
    end = None
    for j in range(start + 1, len(lines)):
        if lines[j] == _CLOSER_MARKER:
            end = j
            break
    if end is None:
        raise AssertionError(
            f"could not locate the stats batch-write heredoc closer in {SCRIPT_PATH}"
        )
    return "\n".join(lines[start : end + 1]) + "\n"


def _write_stubs(repo_root: Path) -> None:
    """Fake fx_engine/ tree: record_many() and mark_batch_attempt() write
    their arguments as JSON under _STUB_OUT_DIR instead of touching a real
    DuckDB file or any live state dir."""
    backend_dir = repo_root / "fx_engine"
    backend_dir.mkdir(parents=True, exist_ok=True)
    (backend_dir / "stats_writer.py").write_text(
        "import json, os\n"
        "from pathlib import Path\n\n"
        "def record_many(rows):\n"
        '    out_dir = Path(os.environ["_STUB_OUT_DIR"])\n'
        "    out_dir.mkdir(parents=True, exist_ok=True)\n"
        '    (out_dir / "record_many.json").write_text(json.dumps(rows, default=str))\n'
    )
    stats_dir = backend_dir / "stats"
    stats_dir.mkdir(parents=True, exist_ok=True)
    (stats_dir / "__init__.py").write_text("")
    (stats_dir / "batch_attempt.py").write_text(
        "import json, os\n"
        "from pathlib import Path\n\n"
        "def mark_batch_attempt(pr, expected_metrics, source=None, db_path=None):\n"
        '    out_dir = Path(os.environ["_STUB_OUT_DIR"])\n'
        "    out_dir.mkdir(parents=True, exist_ok=True)\n"
        '    (out_dir / "mark_batch_attempt.json").write_text(\n'
        '        json.dumps({"pr": pr, "expected_metrics": expected_metrics, "source": source})\n'
        "    )\n"
    )


def _run_case(tmp_path: Path, overrides: dict[str, str]) -> tuple[subprocess.CompletedProcess, Path]:
    stub_root = tmp_path / "stub_repo"
    _write_stubs(stub_root)
    out_dir = tmp_path / "out"

    block = _extract_block(SCRIPT_PATH.read_text())
    harness = tmp_path / "harness.sh"
    harness.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + block)

    env: dict[str, str] = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "REPO_ROOT": str(stub_root),
        "PR": "1",
        "DISC_TAG": "Bug",
        "FIX_CYCLE_COUNT": "1",
        "COST_USD": "0.0",
        "COST_SOURCE": "none",
        "CONFLICT_SCORE": "0",
        "PR_CREATED_AT": "2026-01-02T00:00:00Z",
        "PR_MERGED_STAMP": "2026-01-02T01:00:00Z",
        "SPEC_READY_TS": "2026-01-01T00:00:00Z",
        "REVIEWER_ACCEPT_TS": "2026-01-03T00:00:00Z",
        "_STUB_OUT_DIR": str(out_dir),
    }
    env.update(overrides)

    proc = subprocess.run(
        ["bash", str(harness)],
        capture_output=True,
        text=True,
        env=env,
        cwd=str(tmp_path),
        timeout=60,
    )
    return proc, out_dir


def _recorded_rows(out_dir: Path) -> list[dict]:
    return json.loads((out_dir / "record_many.json").read_text())


# ── (a) hostile string values: verbatim storage, nothing executes ─────────


def test_hostile_values_stored_verbatim_and_inert(tmp_path):
    canary1 = tmp_path / "canary1"
    canary2 = tmp_path / "canary2"
    hostile = (
        'has"quote'
        + "`touch " + str(canary1) + "`"
        + "and$(touch " + str(canary2) + ")"
        + "back\\slash\nnewline-tail"
    )

    proc, out_dir = _run_case(
        tmp_path,
        {"PR": hostile, "DISC_TAG": hostile, "COST_SOURCE": hostile},
    )

    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    assert not canary1.exists(), "backtick command substitution executed"
    assert not canary2.exists(), "$(...) command substitution executed"
    assert "command not found" not in proc.stderr, proc.stderr
    assert "Traceback" not in proc.stderr, proc.stderr

    by_metric = {r["metric"]: r for r in _recorded_rows(out_dir)}
    assert by_metric["time_to_merge_seconds"]["tags"]["pr"] == hostile
    assert by_metric["time_to_merge_seconds"]["tags"]["tag"] == hostile
    cost_row = by_metric["cost_attribution_unresolved_count"]
    assert cost_row["tags"]["resolver"] == hostile


# ── (b) hostile numeric/timestamp values: safe fallbacks, nothing executes ─


def test_hostile_numeric_and_timestamp_inputs_fall_back_safely(tmp_path):
    canary = tmp_path / "canary_b"
    hostile = 'has"quote' + "`touch " + str(canary) + "`" + "and$(touch " + str(canary) + ")back\\slash\ntail"

    proc, out_dir = _run_case(
        tmp_path,
        {
            "FIX_CYCLE_COUNT": hostile,
            "COST_USD": hostile,
            "CONFLICT_SCORE": hostile,
            "PR_CREATED_AT": hostile,
            "SPEC_READY_TS": hostile,
            "REVIEWER_ACCEPT_TS": hostile,
        },
    )

    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    assert not canary.exists(), "hostile numeric/timestamp value executed a command"

    by_metric = {r["metric"]: r for r in _recorded_rows(out_dir)}
    assert by_metric["fix_rounds_per_pr"]["value"] == -1.0
    assert by_metric["pr_file_conflict_score"]["value"] == 0.0
    assert by_metric["reviewer_acceptance_latency_seconds"]["value"] == -1.0


# ── (c) ordinary values: same metric rows as today ─────────────────────────


def test_ordinary_values_produce_expected_metrics(tmp_path):
    proc, out_dir = _run_case(
        tmp_path,
        {
            "PR": "123",
            "DISC_TAG": "Bug",
            "FIX_CYCLE_COUNT": "2",
            "COST_USD": "1.25",
            "COST_SOURCE": "agent_run",
            "CONFLICT_SCORE": "3",
            "SPEC_READY_TS": "2026-01-01T00:00:00Z",
            "PR_CREATED_AT": "2026-01-02T00:00:00Z",
            "REVIEWER_ACCEPT_TS": "2026-01-03T00:00:00Z",
        },
    )

    assert proc.returncode == 0, (proc.stdout, proc.stderr)

    rows = _recorded_rows(out_dir)
    names = {r["metric"] for r in rows}
    assert names == {
        "time_to_merge_seconds",
        "pr_file_conflict_score",
        "reviewer_acceptance_latency_seconds",
        "fix_rounds_per_pr",
        "cost_per_merged_pr_usd",
    }

    by_metric = {r["metric"]: r for r in rows}
    assert by_metric["fix_rounds_per_pr"]["value"] == 2.0
    assert by_metric["pr_file_conflict_score"]["value"] == 3.0
    assert by_metric["cost_per_merged_pr_usd"]["value"] == 1.25
    assert by_metric["reviewer_acceptance_latency_seconds"]["value"] > 0

    for name, row in by_metric.items():
        if name == "cost_per_merged_pr_usd":
            assert row["tags"] == {"pr": "123", "tag": "Bug", "resolver": "agent_run"}
        else:
            assert row["tags"] == {"pr": "123", "tag": "Bug"}

    marker = json.loads((out_dir / "mark_batch_attempt.json").read_text())
    assert marker["pr"] == "123"
    assert set(marker["expected_metrics"]) == names


# ── (d) empty DISC_TAG / COST_SOURCE: fallback to "unknown" / "none" ──────


def test_the_merge_row_is_stamped_with_githubs_time_in_utc(tmp_path):
    # The night the clocks go back: the row must not follow the local clock.
    proc, out_dir = _run_case(tmp_path, {"TZ": "America/Boise",
                                         "PR_CREATED_AT": "2026-11-01T04:52:57Z",
                                         "PR_MERGED_STAMP": "2026-11-01T09:39:35Z"})
    assert proc.returncode == 0, (proc.stdout, proc.stderr)
    rows = json.loads((out_dir / "record_many.json").read_text())
    row = next(r for r in rows if r["metric"] == "time_to_merge_seconds")
    assert row["ts"] == "2026-11-01 09:39:35+00:00"


def test_empty_disc_tag_and_cost_source_fall_back(tmp_path):
    proc, out_dir = _run_case(tmp_path, {"DISC_TAG": "", "COST_SOURCE": ""})

    assert proc.returncode == 0, (proc.stdout, proc.stderr)

    by_metric = {r["metric"]: r for r in _recorded_rows(out_dir)}
    assert by_metric["time_to_merge_seconds"]["tags"]["tag"] == "unknown"
    cost_row = by_metric["cost_attribution_unresolved_count"]
    assert cost_row["tags"]["resolver"] == "none"
