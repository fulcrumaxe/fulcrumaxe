#!/usr/bin/env python3
"""Start of the day, in the engine's own checkout: the last run on main of the tests in
tests/ and fx_engine/tests/.

Prints one short block: green, or red with the first names and the link, or
"not known" when GitHub does not answer. It never takes more than a few seconds
and never fails. In a project that only installed the engine it prints nothing.
"""

from __future__ import annotations

import json
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from fx_engine import project_paths  # noqa: E402

SECONDS = 5.0
NAMES = 3


def engine_checkout(root: Path) -> bool:
    return ((root / "engine" / "manifest.json").is_file()
            and not (root / ".autonomous-team" / "engine-install.json").exists())


def ask(args: list[str], until: float):
    """gh's JSON answer, or None; all calls share one deadline."""
    left = until - time.monotonic()
    if left <= 0:
        return None
    try:
        done = subprocess.run(["gh", *args], capture_output=True, text=True, timeout=left,
                              stdin=subprocess.DEVNULL)
        return json.loads(done.stdout) if done.returncode == 0 else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def clean(text: str) -> str:
    """Text from GitHub on one line: no escape codes, line breaks or direction marks."""
    return "".join(c if c.isprintable() else " " for c in str(text))


def last_run(repo: str, status: str, until: float) -> dict:
    """The newest run of main's own code, {} when GitHub does not say.

    `branch=main` alone matches any head branch of that name, a fork's too. So
    only pushes and hand-started runs from this repository count, asked for per
    event so that other runs cannot push them out of a short list.
    """
    found = []
    for event in ("push", "workflow_dispatch"):
        answer = ask(["api", f"repos/{repo}/actions/workflows/full-suite.yml/runs"
                             f"?branch=main&event={event}&status={status}&per_page=10"], until)
        if answer is None:
            return {}  # half an answer could show an older run as the last one
        found += [run for run in answer.get("workflow_runs", [])
                  if run.get("event") == event
                  and str((run.get("head_repository") or {}).get("full_name")).lower() == repo.lower()]
    return max(found, key=lambda run: run["id"], default={})


def failed_names(repo: str, run_id: int, until: float) -> list[str]:
    jobs = ask(["api", f"repos/{repo}/actions/runs/{run_id}/jobs"], until) or {}
    for job in jobs.get("jobs", []):
        notes = ask(["api", f"repos/{repo}/check-runs/{job['id']}/annotations"], until) or []
        return [n.get("message", "") for n in notes if n.get("title") == "full-suite"]
    return []


def line(repo: str) -> str:
    until = time.monotonic() + SECONDS
    run = last_run(repo, "completed", until) if repo else {}
    sha = clean(run.get("head_sha", ""))[:7]
    if run.get("conclusion") == "success":
        return f"Tests in tests/ and fx_engine/tests/ on main: green ({sha})."
    if run.get("conclusion") not in ("failure", "timed_out"):
        return "Tests in tests/ and fx_engine/tests/ on main: not known."
    out = [f"Tests in tests/ and fx_engine/tests/ on main: RED ({sha}) {clean(run.get('html_url', ''))}"]
    names = failed_names(repo, run["id"], until)[:NAMES]
    if names:
        out.append("  Failing tests, names as GitHub reports them:")
        out += [f"    {clean(name)[:160]}" for name in names]
    return "\n".join(out)


def main(argv=None) -> int:
    args = list(sys.argv[1:] if argv is None else argv)
    if args[:1] == ["--last-green"]:
        # For the workflow: the id of the run whose test count is compared.
        run = last_run(args[1], "success", time.monotonic() + 60)
        print(run.get("id", ""))
        return 0
    repo = (args + [""])[0]
    if engine_checkout(project_paths.install_root()):
        print(line(repo))
    return 0


if __name__ == "__main__":
    sys.exit(main())
