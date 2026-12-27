#!/usr/bin/env python3
"""Start of the day, in the engine's own checkout: the last full-suite run on main.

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


def failed_names(repo: str, run_id: int, until: float) -> list[str]:
    jobs = ask(["api", f"repos/{repo}/actions/runs/{run_id}/jobs"], until) or {}
    for job in jobs.get("jobs", []):
        notes = ask(["api", f"repos/{repo}/check-runs/{job['id']}/annotations"], until) or []
        return [n.get("message", "") for n in notes if n.get("title") == "full-suite"]
    return []


def line(repo: str) -> str:
    until = time.monotonic() + SECONDS
    runs = ask(["run", "list", "--repo", repo, "--workflow", "full-suite.yml", "--branch", "main",
                "--status", "completed", "--limit", "1",
                "--json", "conclusion,databaseId,url,headSha"], until) if repo else None
    run = runs[0] if runs else {}
    if run.get("conclusion") == "success":
        return f"Full test suite on main: green ({run.get('headSha', '')[:7]})."
    if run.get("conclusion") not in ("failure", "timed_out"):
        return "Full test suite on main: not known."
    names = failed_names(repo, run["databaseId"], until)
    return "\n".join([f"Full test suite on main: RED ({run.get('headSha', '')[:7]}) {run.get('url', '')}",
                      *(f"  {name[:160]}" for name in names[:NAMES])])


def main(argv=None) -> int:
    repo = (list(sys.argv[1:] if argv is None else argv) + [""])[0]
    if engine_checkout(project_paths.install_root()):
        print(line(repo))
    return 0


if __name__ == "__main__":
    sys.exit(main())
