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
