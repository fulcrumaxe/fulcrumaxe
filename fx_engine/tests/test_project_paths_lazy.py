"""Mixed backend modules resolve project paths at use, not at import (NS-B2).

Each case runs in a fresh interpreter, because fx_paths caches per process.
Two properties per module family:

  * importing succeeds from a cwd whose project is broken (a malformed
    engine-install.json, or a layout-2 project with no engine dir), and the
    error surfaces only when a project path is asked for;
  * layout 1 resolves exactly where the file-relative root used to: the engine
    checkout, from a cwd outside any git repo and from a cwd inside the checkout.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent

# (module, call that returns a project path, path relative to the project root)
ACCESSORS = {
    "api / rbac / kpi / health / notifier / active loops": [
        ("fx_engine.api", "_metrics_file()", ".autonomous-team/loop-metrics.jsonl"),
        ("fx_engine.deps.rbac", "_config_file()", ".autonomous-team/config.json"),
        ("fx_engine.kpi_engine", "kpi_out()", ".autonomous-team/kpi.json"),
        ("fx_engine.kpi_engine", "metrics_path()", ".autonomous-team/loop-metrics.jsonl"),
        ("fx_engine.health_monitor", "_default_metrics_path()", ".autonomous-team/loop-metrics.jsonl"),
        ("fx_engine.health_monitor", "_loop_runs_dir()", ".autonomous-team/loop-runs"),
        ("fx_engine.notifier", "_config_file()", ".autonomous-team/config.json"),
        ("fx_engine.notifier", "_notif_log()", ".autonomous-team/notification-log.jsonl"),
        ("fx_engine.active_loops", "active_loops_path()", ".autonomous-team/active-loops.json"),
    ],
    "routers / spawn queue / replay / schema validator": [
        ("fx_engine.routers.rpc", "_token_path()", ".autonomous-team/dashboard-token"),
        ("fx_engine.routers.streams", "_metrics_file()", ".autonomous-team/loop-metrics.jsonl"),
        ("fx_engine.routers.spawn_queue_get", "_project_root()", ""),
        ("fx_engine.spawn_queue", '_state_file("spawn-queue.json")', ".autonomous-team/spawn-queue.json"),
        ("fx_engine.replay", '_state_dir() / "replays"', ".autonomous-team/replays"),
        ("fx_engine.schema_validator", '_project_file(Path(".autonomous-team") / "config.json")',
         ".autonomous-team/config.json"),
    ],
    "server": [
        ("fx_engine.server", "_repo_root()", ""),
        ("fx_engine.server", "_token_path()", ".autonomous-team/dashboard-token"),
        ("fx_engine.server", "_own_agent_feed_path()", ".autonomous-team/agent-feed.jsonl"),
    ],
    "agent feed / backup / status page / health report": [
        ("fx_engine.agent_feed", "_feed_path()", ".autonomous-team/agent-feed.jsonl"),
        ("fx_engine.agent_feed", "_archive_dir()", "archive/agent-feed"),
        ("fx_engine.backup", "_backup_dir()", ".autonomous-team/backups"),
        ("fx_engine.status_page", "_default_output()", "wiki/Project-Status.md"),
        ("fx_engine.health_report", "_team_dir()", ".autonomous-team"),
        ("fx_engine.health_report", "_worktrees_dir()", ".claude/worktrees"),
    ],
    "releases / analytics / subscription / team status": [
        ("fx_engine.release_manager", "_releases_dir()", ".autonomous-team/releases"),
        ("fx_engine.release_manager", "_schema_path()", ".autonomous-team/schemas/release.schema.json"),
        ("fx_engine.release_backfill", "_releases_dir()", ".autonomous-team/releases"),
        ("fx_engine.analytics_engineer", "_analytics_dir()", "wiki/analytics"),
        ("fx_engine.analytics_engineer", "_releases_dir()", ".autonomous-team/releases"),
        ("fx_engine.subscription_usage", "_plans_file()", ".autonomous-team/subscription-plans.json"),
        ("fx_engine.subscription_usage", "_config_file()", ".autonomous-team/config.json"),
        ("fx_engine.team_status", "_project_root()", ""),
    ],
    "analysts / watchers / lanes": [
        ("fx_engine.run_analyst", "_agent_feed()", ".autonomous-team/agent-feed.jsonl"),
        ("fx_engine.run_analyst", "_run_reports_dir()", ".autonomous-team/run-reports"),
        ("fx_engine.live_analyst_daemon", "_pid_file()", ".autonomous-team/live-analyst.pid"),
        ("fx_engine.worktree_state_watcher", "_manifest_path()", ".autonomous-team/state-symlinks.json"),
        ("fx_engine.worktree_state_watcher", "_registry_path()", ".autonomous-team/worktrees.json"),
        ("fx_engine.prompt_lane.sdk_lane", "_repo_root()", ""),
    ],
    "stats / agent retros": [
        ("fx_engine.stats.analyst_findings", "run_reports_dir()", ".autonomous-team/run-reports"),
        ("fx_engine.stats.dial_rejections", "hook_events_dir()", ".autonomous-team/hook-events"),
        ("fx_engine.stats.debater", "_default_feed()", ".autonomous-team/agent-feed.jsonl"),
        ("fx_engine.agent_retros", "legacy_retros_file()", ".autonomous-team/agent-retros.jsonl"),
    ],
}


def _run(family: str, cwd: Path, extra_env: dict | None = None) -> dict:
    """Import every module of the family in a fresh interpreter from cwd, then
    call each accessor; report the result or the exception class per accessor."""
    code = (
        "import importlib, json, sys\n"
        "from pathlib import Path\n"
        f"cases = {ACCESSORS[family]!r}\n"
        "out = {}\n"
        "for mod, call, _rel in cases:\n"
        "    m = importlib.import_module(mod)\n"  # must not raise
        "    try:\n"
        "        out[mod + ':' + call] = ['ok', str(eval(call, vars(m)))]\n"
        "    except Exception as e:\n"
        "        out[mod + ':' + call] = ['err', type(e).__name__]\n"
        "print(json.dumps(out))\n"
    )
    env = {k: v for k, v in os.environ.items() if not k.startswith("FX_")}
    env.pop("AF_AGENT_FEED", None)
    env["PYTHONPATH"] = str(ROOT)
    env.setdefault("AUTONOMOUS_TEAM_REPO", "fulcrumaxe/fulcrumaxe")
    env.setdefault("AUTONOMOUS_TEAM_STATE_DIR", str(cwd / "_state"))
    env.update(extra_env or {})
    r = subprocess.run([sys.executable, "-c", code], cwd=cwd, env=env,
                       capture_output=True, text=True, timeout=120)
    assert r.returncode == 0, r.stderr[-2000:]
    return json.loads(r.stdout.strip().splitlines()[-1])


def _git_project(path: Path, install_json: str | None) -> Path:
    path.mkdir()
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    if install_json is not None:
        (path / ".autonomous-team").mkdir()
        (path / ".autonomous-team" / "engine-install.json").write_text(install_json)
    return path


@pytest.mark.parametrize("family", list(ACCESSORS))
@pytest.mark.parametrize("install_json", ["{not json", '{"layout": 2}'], ids=["malformed", "layout2-no-engine"])
def test_import_succeeds_in_a_broken_project_and_the_error_comes_at_use(family, install_json, tmp_path):
    project = _git_project(tmp_path / "proj", install_json)
    got = _run(family, project)
    assert got, "no accessors ran"
    assert {v[0] for v in got.values()} == {"err"}, got
    assert {v[1] for v in got.values()} == {"FxPathsError"}, got


@pytest.mark.parametrize("family", list(ACCESSORS))
def test_layout1_resolves_to_the_engine_checkout_from_any_cwd(family, tmp_path):
    outside = tmp_path / "not-a-repo"
    outside.mkdir()
    # fx_engine/hooks shadows the top-level `hooks` package when cwd is fx_engine/,
    # which breaks importing fx_engine.server there whatever the paths do.
    cwds = (outside, ROOT) if family == "server" else (outside, ROOT, ROOT / "fx_engine")
    for cwd in cwds:
        got = _run(family, cwd)
        for mod, call, rel in ACCESSORS[family]:
            expected = (ROOT / rel) if rel else ROOT
            if mod == "fx_engine.replay":
                expected = ROOT / rel
            assert got[f"{mod}:{call}"] == ["ok", str(expected)], (cwd, mod, call, got)
