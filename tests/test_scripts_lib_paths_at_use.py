"""Ruling 150: script-lib modules resolve project paths at call time.

Each test fails against the old import-time constants: the module either has no
accessor, or the accessor is frozen to the root seen at import.
"""
from __future__ import annotations

import sys
from pathlib import Path

import pytest

_ENGINE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_ENGINE))
sys.path.insert(0, str(_ENGINE / "scripts" / "lib"))

import external_intake_gate as eig  # noqa: E402
import route_discussion_wiring as rdw  # noqa: E402
import trust_id_resolver as tir  # noqa: E402
import instruction_paths as ip  # noqa: E402
from fx_engine import project_paths  # noqa: E402


@pytest.fixture
def moved(monkeypatch, tmp_path):
    """Point project_paths at a directory chosen after the modules imported."""
    monkeypatch.setattr(project_paths, "root", lambda: str(tmp_path))
    monkeypatch.setattr(project_paths, "main_root", lambda: str(tmp_path / "main"))
    monkeypatch.setattr(project_paths, "trusted_main_root", lambda: str(tmp_path / "main"))
    return tmp_path


def test_no_import_time_path_constants():
    for mod, names in ((eig, ("_DEFAULT_CONFIG_PATH",)), (tir, ("_DEFAULT_CONFIG_PATH",)),
                       (rdw, ("_DEFAULT_CONFIG_PATH", "_AUDIT_LOG"))):
        for n in names:
            assert not hasattr(mod, n), f"{mod.__name__}.{n} is still resolved at import"


def test_trust_config_paths_follow_main_root_at_call_time(moved):
    want = moved / "main" / ".autonomous-team" / "config.json"
    assert eig._default_config_path() == want
    assert tir._default_config_path() == want
    assert rdw._default_config_path() == want


def test_route_audit_log_follows_root_at_call_time(moved):
    assert rdw._audit_log() == moved / ".autonomous-team" / "route-decisions.jsonl"


def test_instruction_paths_reads_config_from_call_time_root(moved, monkeypatch):
    monkeypatch.delenv("AUTONOMOUS_TEAM_REPO", raising=False)
    cfg = moved / ".autonomous-team"
    cfg.mkdir()
    (cfg / "config.json").write_text('{"code_repo": "o/r"}')
    assert ip._resolve_code_repo() == "o/r"


def test_import_does_not_touch_project_root(monkeypatch):
    """Re-importing with a project_paths that raises must still succeed."""
    def boom():
        raise RuntimeError("no project")

    monkeypatch.setattr(project_paths, "root", boom)
    monkeypatch.setattr(project_paths, "main_root", boom)
    for name in ("trust_id_resolver", "route_discussion_wiring", "instruction_paths"):
        monkeypatch.delitem(sys.modules, name, raising=False)
        __import__(name)


# ---- scripts and dashboard -------------------------------------------------

import importlib.util  # noqa: E402


def _load(name, rel):
    spec = importlib.util.spec_from_file_location(name, _ENGINE / rel)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_loop_snapshot_paths_follow_root_at_call_time(moved):
    mod = _load("lss_at_use", "scripts/loop-subsystem-snapshot.py")
    for gone in ("REPO_ROOT", "AT", "CURSOR_FILE", "EVENT_FEED", "SPAWN_QUEUE"):
        assert not hasattr(mod, gone)
    assert mod._cursor_file() == moved / ".autonomous-team" / "loop-snapshot-cursor.json"
    assert mod._event_feed() == moved / ".autonomous-team" / "agent-feed.jsonl"


def test_migrate_loop_metrics_default_follows_root_at_call_time(moved):
    mod = _load("mlm_at_use", "scripts/migrate-loop-metrics.py")
    assert not hasattr(mod, "_DEFAULT_METRICS")
    assert mod._default_metrics() == moved / ".autonomous-team" / "loop-metrics.jsonl"


def test_spec_context_oracle_retros_and_child_env_follow_root(moved):
    mod = _load("sco_at_use", "scripts/spec-context-oracle.py")
    assert not hasattr(mod, "RETROS_FILE")
    assert mod._retros_file() == moved / ".autonomous-team" / "agent-retros.jsonl"
    assert mod._child_env()["FX_PROJECT_ROOT"] == str(moved)


def test_dashboard_feed_follows_root_at_call_time(moved):
    pytest.importorskip("aiohttp")
    mod = _load("dash_at_use", "dashboard/server.py")
    assert not hasattr(mod, "_AGENT_FEED")
    assert mod._agent_feed() == moved / ".autonomous-team" / "agent-feed.jsonl"


# ---- real anchoring of the trust config (no main_root monkeypatch) ----------

import json  # noqa: E402
import shutil  # noqa: E402
import subprocess  # noqa: E402


def _decoy(tmp_path, who):
    d = tmp_path / ("decoy-" + who)
    (d / ".autonomous-team").mkdir(parents=True)
    (d / ".autonomous-team" / "config.json").write_text(json.dumps({"maintainer_allowlist": [who]}))
    return d


@pytest.fixture
def fresh_paths(monkeypatch):
    from fx_engine import fx_paths, repo_root

    def reset():
        fx_paths._reset_for_tests()
        repo_root._clear_caches()

    reset()
    yield
    reset()


def test_trust_config_ignores_env_steering(monkeypatch, tmp_path, fresh_paths):
    decoy = _decoy(tmp_path, "env-attacker")
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO_ROOT", str(decoy))
    monkeypatch.setenv("FX_PROJECT_ROOT", str(decoy))
    monkeypatch.setenv("FX_LAYOUT", "1")
    from fx_engine import fx_paths, repo_root

    fx_paths._reset_for_tests()
    repo_root._clear_caches()
    for path in (eig._default_config_path(), tir._default_config_path(), rdw._default_config_path()):
        assert decoy not in path.parents, path
    assert "env-attacker" not in (eig._load_config().get("maintainer_allowlist") or [])


def test_trust_config_from_linked_worktree_reads_main_checkout(monkeypatch, tmp_path, fresh_paths):
    """An engine tree that is a linked worktree still answers the main checkout."""
    if shutil.which("git") is None:
        pytest.skip("git missing")
    main = tmp_path / "main"
    main.mkdir()
    g = lambda *a, cwd=main: subprocess.run(  # noqa: E731
        ["git", "-c", "user.email=t@t", "-c", "user.name=t", *a], cwd=cwd, check=True,
        capture_output=True)
    g("init", "-q")
    (main / ".autonomous-team").mkdir()
    (main / ".autonomous-team" / "config.json").write_text(json.dumps({"maintainer_allowlist": ["main-op"]}))
    (main / "fx_engine").mkdir()
    (main / "fx_engine" / "x.py").write_text("")
    g("add", ".")
    g("commit", "-q", "-m", "x")
    wt = tmp_path / "linked"
    g("worktree", "add", "-q", str(wt), "-b", "wtb")
    from fx_engine import repo_root

    monkeypatch.setattr(repo_root, "_MODULE_ANCHOR", wt)  # this engine copy lives in the linked tree
    monkeypatch.setattr(project_paths.fx_paths, "_LIB_ENGINE", str(wt))
    repo_root._clear_caches()
    assert Path(project_paths.trusted_main_root()).resolve() == main.resolve()
    assert eig._default_config_path().resolve() == (main / ".autonomous-team" / "config.json").resolve()
    assert eig._load_config()["maintainer_allowlist"] == ["main-op"]


def test_trusted_main_root_ignores_git_env_vars(monkeypatch, tmp_path, fresh_paths):
    """GIT_DIR / GIT_WORK_TREE pointing at a decoy repo must not move the answer."""
    if shutil.which("git") is None:
        pytest.skip("git missing")
    g = lambda *a, cwd: subprocess.run(  # noqa: E731
        ["git", "-c", "user.email=t@t", "-c", "user.name=t", *a], cwd=cwd, check=True,
        capture_output=True)
    real = tmp_path / "real"
    decoy = tmp_path / "decoy"
    for d in (real, decoy):
        d.mkdir()
        g("init", "-q", cwd=d)
        (d / "f").write_text("x")
        g("add", ".", cwd=d)
        g("commit", "-q", "-m", "x", cwd=d)
    from fx_engine import repo_root

    monkeypatch.setattr(repo_root, "_MODULE_ANCHOR", real)
    monkeypatch.setattr(project_paths.fx_paths, "_LIB_ENGINE", str(real))
    monkeypatch.setenv("GIT_DIR", str(decoy / ".git"))
    monkeypatch.setenv("GIT_WORK_TREE", str(decoy))
    monkeypatch.setenv("GIT_COMMON_DIR", str(decoy / ".git"))
    repo_root._clear_caches()
    assert Path(project_paths.trusted_main_root()).resolve() == real.resolve()
