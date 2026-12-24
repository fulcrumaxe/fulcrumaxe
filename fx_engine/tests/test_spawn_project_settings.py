"""A layout 2 project's settings, not the engine folder's, go into a builder's prompt.

Each case runs the engine from a copy installed in a scratch project, in a
fresh interpreter, because the values are read at import.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent.parent


@pytest.fixture()
def project(tmp_path):
    proj = tmp_path / "my project"
    engine = proj / ".fulcrumaxe" / "engine"
    shutil.copytree(ROOT / "fx_engine", engine / "fx_engine",
                    ignore=shutil.ignore_patterns("__pycache__", "tests"))
    team = proj / ".autonomous-team"
    team.mkdir()
    (team / "engine-install.json").write_text('{"layout": 2}')
    _settings(proj, {"repo": "acme/widget", "code_repo": "acme/widget-code"})
    (team / "config.json").write_text(json.dumps({"gates": {"auto_merge": False}}))
    subprocess.run(["git", "init", "-q", str(proj)], check=True)
    subprocess.run(["git", "init", "-q", str(proj / "vendored")], check=True)
    subprocess.run(["git", "-C", str(proj / "vendored"), "remote", "add", "origin",
                    "https://github.com/someone/else.git"], check=True)
    return proj


def _settings(proj: Path, data) -> None:
    text = data if isinstance(data, str) else json.dumps(data)
    (proj / ".autonomous-team" / "project.json").write_text(text)


def _run(proj: Path, code: str, cwd: Path | None = None) -> subprocess.CompletedProcess:
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("FX_", "AUTONOMOUS_TEAM_", "AF_"))}
    env["PYTHONPATH"] = str(proj / ".fulcrumaxe" / "engine")
    env["AUTONOMOUS_TEAM_STATE_DIR"] = str(proj.parent / "state")
    return subprocess.run([sys.executable, "-c", code], cwd=cwd or proj, env=env,
                          capture_output=True, text=True, timeout=60)


SLUGS = "from fx_engine import spawn_templates as t; print(t._REPO, t._CODE_REPO)"


@pytest.mark.parametrize("where", [".", "vendored"])
def test_both_repos_are_the_projects_from_any_folder_of_it(project, where):
    r = _run(project, SLUGS, project / where)
    assert r.stdout.split() == ["acme/widget", "acme/widget-code"], r.stderr


def test_gates_are_read_from_the_projects_config(project):
    r = _run(project, "from fx_engine.control_plane import ControlPlane as C\n"
                      "c = C(); c.load(); print(c._data['gates']['auto_merge'])")
    assert r.stdout.strip() == "False", r.stderr


PERSONS = ("Create scripts/drain-pending-prs.sh for our app, run $AGENT_REPO_ROOT/scripts/preflight-fast.sh "
           "and read .claude/agents/executor.md")


@pytest.mark.parametrize("layout", [1, 2])
def test_only_the_engines_text_gets_the_installed_paths(project, layout):
    engine = project / ".fulcrumaxe" / "engine"
    shutil.copytree(ROOT / "scripts", engine / "scripts", ignore=shutil.ignore_patterns("node_modules"))
    if layout == 1:
        engine = project
        for part in ("fx_engine", "scripts"):
            shutil.move(str(project / ".fulcrumaxe" / "engine" / part), str(project / part))
        (project / ".autonomous-team" / "engine-install.json").write_text("{}")
    own = project / "scripts" / "preflight-fast.sh"
    own.parent.mkdir(exist_ok=True)
    own.touch(exist_ok=True)
    code = ("import sys\nfrom fx_engine.prompt_builder import SpawnPrompt\n"
            f"print(SpawnPrompt(role='executor', discussion=1, task_prompt={PERSONS!r},\n"
            "  worktree_unprovisioned=True, worktree_unprovisioned_reason='agent_tool_provisions',\n"
            "  agent_scratchpad='note: scripts/run-guards.sh is mine').render())")
    env = dict(os.environ)
    r = subprocess.run([sys.executable, "-c", code], cwd=project, capture_output=True, text=True, timeout=60,
                       env={**{k: v for k, v in env.items() if not k.startswith(("FX_", "AUTONOMOUS_TEAM_", "AF_"))},
                            "PYTHONPATH": str(engine), "AUTONOMOUS_TEAM_STATE_DIR": str(project.parent / "state")})
    assert r.returncode == 0, r.stderr
    assert PERSONS in r.stdout
    assert "note: scripts/run-guards.sh is mine" in r.stdout
    assert "--git-common-dir" in r.stdout
    engines_own = r.stdout.replace(PERSONS, "")
    # The engine's gate is the engine's file, although the project has one of that name.
    named = ".fulcrumaxe/engine/scripts/preflight-fast.sh"
    assert (named in engines_own) == (layout == 2)


def test_other_folders_and_git_refs_are_left_alone():
    from fx_engine.engine_text import installed_paths

    for text in ("$HOME/scripts/preflight-fast.sh", "$TMPDIR/scripts/preflight-fast.sh",
                 "${ENGINE_ROOT}/scripts/preflight-fast.sh", "git show code-plane/main:scripts/preflight-fast.sh",
                 "scripts/no-such-file.sh"):
        assert installed_paths(text, str(ROOT), ".fulcrumaxe/engine") == text
    for text, want in (("$AGENT_REPO_ROOT/scripts/preflight-fast.sh", "$AGENT_REPO_ROOT/E/scripts/preflight-fast.sh"),
                       ("./scripts/preflight-fast.sh", "E/scripts/preflight-fast.sh")):
        assert installed_paths(text, str(ROOT), "E") == want


@pytest.mark.parametrize("settings", [
    {"repo": "x/y; touch z"},
    {"repo": ["a"]},
    {"repo": "acme/widget", "code_repo": "a/b$(touch z)"},
    "{not json",
], ids=["command", "list", "code-repo", "broken-file"])
def test_a_bad_repo_setting_imports_and_refuses_to_render(project, settings):
    _settings(project, settings)
    r = _run(project, "from fx_engine import spawn_templates as t\n"
                      "print('imported')\n"
                      "t.render('executor', {}, ignore_unknown=True)")
    assert "imported" in r.stdout, r.stderr
    assert r.returncode != 0 and "project.json" in r.stderr or "code_repo" in r.stderr, r.stderr
    assert "touch z" not in r.stdout
