"""scripts/tests/test_auto_plan_exported_out.py

Regression test: inside the nix dev shell, `out` is exported
(`out=/…/outputs/out`). `scripts/auto-plan.sh`'s `spec_ready_backlog()` used
to do `local out; out=$(gh api graphql …)`. Bash's `local` keeps the export
attribute of an already-exported name, so the whole GraphQL response landed
in the environment of every child process the function spawned. Open
Discussions' bodies routinely total well past Linux's 128 KiB single
environment-string cap (`MAX_ARG_STRLEN`), so every `exec` inside the
function failed with E2BIG — silently, because the parse step redirected
stderr to `/dev/null`.

The fix renames the capture variable to `_ap_resp` (a name no toolchain
exports) and surfaces the last line of the parse step's stderr on failure
instead of swallowing it.

This test never talks to the real GitHub API: `gh` is replaced on PATH with
a stub script that reads a canned response from a file, so the test is fast
and deterministic. `out` is exported into the subprocess environment
explicitly, so this test reproduces the bug regardless of whether pytest
itself happens to run inside `nix develop`.

Two cases:
  1. A GraphQL payload safely over 128 KiB (60 padded SPEC_READY Discussion
     bodies) must be parsed correctly — the plan's SPEC_READY Backlog section
     must report all 60 and must not contain "parse error". Pre-fix, this
     case fails with E2BIG under an exported `out` (see the PR description
     for the captured failing run against the pre-fix script).
  2. A malformed-JSON payload must still fail to parse, but the fallback
     line must now say why: it must start with
     "- (parse error reading SPEC_READY backlog" and must carry some of
     Python's own stderr (e.g. "JSONDecodeError" or "Expecting value").
"""
from __future__ import annotations

import json
import os
import re
import stat
import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
AUTO_PLAN = REPO_ROOT / "scripts" / "auto-plan.sh"

# Payload must exceed Linux's MAX_ARG_STRLEN (128 KiB = 131072 bytes) — that
# is the exact threshold the bug trips on when the capture variable is
# exported. Padding is grown until the encoded payload clears it with margin.
_MIN_PAYLOAD_BYTES = 131072
_NODE_COUNT = 60

_SECTION_RE = re.compile(
    r"### SPEC_READY Backlog\n(.*?)\n## ", re.DOTALL
)


def _build_large_spec_ready_payload(count: int = _NODE_COUNT, min_bytes: int = _MIN_PAYLOAD_BYTES) -> str:
    pad_len = 2200
    while True:
        nodes = [
            {
                "number": 9000 + i,
                "title": f"Padding SPEC_READY discussion {i}",
                "body": (
                    "<!-- STATUS:SPEC_READY SINCE:2026-01-01T00:00:00Z -->\n"
                    f"```py scripts/tests/fixtures/padding_{i}.py\n```\n"
                    + ("x" * pad_len)
                ),
            }
            for i in range(count)
        ]
        payload = {"data": {"repository": {"discussions": {"nodes": nodes}}}}
        encoded = json.dumps(payload)
        if len(encoded.encode("utf-8")) > min_bytes:
            return encoded
        pad_len += 500


def _write_stub_gh(bin_dir: Path, payload_file: Path) -> None:
    stub = bin_dir / "gh"
    stub.write_text(
        "#!/usr/bin/env bash\n"
        "if [[ \"$1\" == \"api\" && \"$2\" == \"graphql\" ]]; then\n"
        f"  cat {payload_file}\n"
        "  exit 0\n"
        "elif [[ \"$1\" == \"pr\" && \"$2\" == \"list\" ]]; then\n"
        "  echo '[]'\n"
        "  exit 0\n"
        "else\n"
        "  echo \"stub gh: unhandled command: $*\" >&2\n"
        "  exit 1\n"
        "fi\n"
    )
    stub.chmod(
        stub.stat().st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH
    )


def _run_auto_plan(tmp_path: Path, payload_text: str, date: str) -> tuple[int, str]:
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    payload_file = tmp_path / "payload.json"
    payload_file.write_text(payload_text)
    _write_stub_gh(bin_dir, payload_file)

    plan_file = REPO_ROOT / ".autonomous-team" / f"PLAN-{date}.md"
    plan_file.parent.mkdir(exist_ok=True)  # absent in a fresh clone
    plan_file.unlink(missing_ok=True)

    env = dict(os.environ)
    env["PATH"] = f"{bin_dir}:{env.get('PATH', '')}"
    # The precondition that triggers the bug: `out` exported in the
    # environment auto-plan.sh's own shell inherits, exactly as the nix dev
    # shell exports it.
    env["out"] = "/nix/store/stub-outputs-path/out"

    try:
        proc = subprocess.run(
            ["bash", str(AUTO_PLAN), "--date", date, "--force"],
            cwd=REPO_ROOT,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        if not plan_file.exists():
            return proc.returncode, ""
        content = plan_file.read_text()
        return proc.returncode, content
    finally:
        plan_file.unlink(missing_ok=True)


def _spec_ready_section(plan_content: str) -> str:
    m = _SECTION_RE.search(plan_content)
    assert m, f"could not find SPEC_READY Backlog section in plan:\n{plan_content}"
    return m.group(1)


def test_large_payload_with_out_exported_parses_correctly(tmp_path: Path) -> None:
    payload = _build_large_spec_ready_payload()
    assert len(payload.encode("utf-8")) > _MIN_PAYLOAD_BYTES

    rc, content = _run_auto_plan(tmp_path, payload, date="2099-03-01")
    assert rc == 0, f"auto-plan.sh exited {rc}, plan content:\n{content}"

    section = _spec_ready_section(content)
    assert "parse error" not in section, f"SPEC_READY section still reports a parse error:\n{section}"
    assert f"**{_NODE_COUNT} SPEC_READY:**" in section, f"expected {_NODE_COUNT} SPEC_READY, got:\n{section}"


def test_malformed_json_reports_parse_error_with_stderr(tmp_path: Path) -> None:
    rc, content = _run_auto_plan(tmp_path, "{this is not valid json", date="2099-03-02")
    assert rc == 0, f"auto-plan.sh exited {rc}, plan content:\n{content}"

    section = _spec_ready_section(content)
    lines = [ln for ln in section.splitlines() if ln.strip()]
    assert lines, f"SPEC_READY section unexpectedly empty:\n{section}"
    assert lines[0].startswith("- (parse error reading SPEC_READY backlog"), (
        f"expected a parse-error line naming the section, got:\n{lines[0]}"
    )
    assert ("JSONDecodeError" in section) or ("Expecting value" in section), (
        f"expected Python's own stderr to surface in the parse-error line:\n{section}"
    )


if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-v"]))
