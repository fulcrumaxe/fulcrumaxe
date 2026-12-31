"""The loop tick's poll and panel figures use the folder project.json names, with the variable unset."""
import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
duckdb = pytest.importorskip("duckdb")

GH_STUB = """#!/bin/sh
case "$*" in
  *"labels=needs-boss"*) echo '[[]]' ;;
  *"--slurp"*) echo '[[{"id": 1, "node_id": "IC_1", "author_association": "MEMBER", "body": "needs-boss a or b"}]]' ;;
  *"issues/comments/"*) echo '{"id": 1, "author_association": "MEMBER", "body": "needs-boss a or b"}' ;;
  *) exit 1 ;;
esac
"""


def test_a_layout_1_project_that_names_state_dir_only_in_project_json(tmp_path):
    project, home, state, bindir = (tmp_path / n for n in ("project", "home", "state", "bin"))
    for tree in ("scripts", "fx_engine", "hooks", "schemas"):
        shutil.copytree(ROOT / tree, project / tree, ignore=shutil.ignore_patterns("__pycache__"))
    (project / ".autonomous-team").mkdir()
    (project / ".autonomous-team" / "project.json").write_text(json.dumps({"repo": "o/r", "state_dir": str(state)}))
    for d in (home, state, bindir):
        d.mkdir()
    (bindir / "gh").write_text(GH_STUB)
    (bindir / "gh").chmod(0o755)
    duckdb.connect(str(state / "stats.duckdb")).close()
    env = {k: v for k, v in os.environ.items()
           if k not in ("AUTONOMOUS_TEAM_STATE_DIR", "STATS_DB_PATH", "METRICS_FILE", "PYTEST_CURRENT_TEST")
           and not k.startswith(("AF_", "GH_", "GITHUB_", "FULCRUMAXE_"))}
    env.update(HOME=str(home), PATH=f"{bindir}:{env['PATH']}", AF_METRICS_ORIGIN="cron",
               ENGINE_TEAM_LOG_REPO="o/r", ENGINE_TEAM_LOG_ISSUE="9")
    subprocess.run(["git", "init", "-q", str(project)], check=True, env=env)

    done = subprocess.run(["bash", str(project / "scripts" / "append-loop-metrics.sh"),
                           "--duration-seconds", "1", "--agents-spawned", "0", "--prs-merged", "0",
                           "--discussions-scanned", "0", "--prs-scanned", "0"],
                          cwd=project, env=env, capture_output=True, text=True, timeout=150)
    assert done.returncode == 0, done.stderr[-2000:]
    default = home / ".autonomous-forever-state"
    for name in ("engine-team-log-cursor.json", "engine-asks.json", "panel-stats.json"):
        assert (state / name).exists(), (name, done.stderr[-2000:])
        assert not (default / name).exists(), name
