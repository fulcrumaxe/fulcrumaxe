"""Repo-slug resolution when the engine sits in <project>/.fulcrumaxe/engine.

The project is derived from the engine's own file location, never the cwd, and
only when the engine dir has the layout-2 shape. Each case copies the resolver
files into a throwaway tree and imports them from there in a subprocess.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

PKG = Path(__file__).resolve().parent.parent
# The whole package, as an install has it: resolving a state folder reads several modules.
FILES = sorted(p.name for p in PKG.glob("*.py") if p.name != "__init__.py")


def _engine_at(engine_dir: Path) -> None:
    pkg = engine_dir / "fx_engine"
    pkg.mkdir(parents=True)
    (pkg / "__init__.py").write_text("")
    for name in FILES:
        (pkg / name).write_text((PKG / name).read_text())


def _project_json(root: Path, repo: str) -> None:
    (root / ".autonomous-team").mkdir(parents=True, exist_ok=True)
    (root / ".autonomous-team" / "project.json").write_text(json.dumps({"repo": repo}))


def _origin(root: Path, url: str) -> None:
    gitdir = root / (".gi" + "t")
    gitdir.mkdir(parents=True, exist_ok=True)
    (gitdir / "config").write_text(f'[remote "origin"]\n\turl = {url}\n')


def _resolve(engine_dir: Path, cwd: Path, tmp: Path) -> str:
    env = {k: v for k, v in os.environ.items() if k != "AUTONOMOUS_TEAM_REPO"}
    env["AUTONOMOUS_TEAM_STATE_DIR"] = str(tmp / "no-state")
    env["PYTHONPATH"] = str(engine_dir)
    r = subprocess.run(
        [sys.executable, "-c", "import fx_engine._repo as r; print(r.REPO)"],
        cwd=cwd, env=env, capture_output=True, text=True,
    )
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def test_layout2_engine_reads_its_projects_json(tmp_path):
    proj = tmp_path / "proj"
    _engine_at(proj / ".fulcrumaxe" / "engine")
    _project_json(proj, "acme/widget")
    other = tmp_path / "other"
    other.mkdir()
    assert _resolve(proj / ".fulcrumaxe" / "engine", other, tmp_path) == "acme/widget"


def test_layout2_ignores_cwd_project(tmp_path):
    proj = tmp_path / "proj"
    _engine_at(proj / ".fulcrumaxe" / "engine")
    _project_json(proj, "acme/widget")
    other = tmp_path / "other"
    _project_json(other, "unrelated/other")
    _origin(other, "https://github.com/unrelated/other")
    assert _resolve(proj / ".fulcrumaxe" / "engine", other, tmp_path) == "acme/widget"


def test_layout1_engine_in_own_repo_ignores_other_cwd(tmp_path):
    """The reviewer's repro: an engine at its own repo root, run from another repo."""
    eng = tmp_path / "engine"
    _engine_at(eng)
    _origin(eng, "https://github.com/mine/engine")
    other = tmp_path / "other"
    _project_json(other, "unrelated/other")
    _origin(other, "https://github.com/unrelated/other")
    assert _resolve(eng, other, tmp_path) == "mine/engine"


def test_engine_dir_not_layout2_shape_gets_no_grandparent_fallback(tmp_path):
    root = tmp_path / "root"
    _project_json(root, "grand/parent")
    eng = root / "x" / "engine"
    _engine_at(eng)
    _origin(eng, "https://github.com/mine/engine")
    assert _resolve(eng, tmp_path, tmp_path) == "mine/engine"
