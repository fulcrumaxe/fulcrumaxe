"""backend/project_paths.py -- the root that project-side paths hang from.

Mixed modules used to build `.autonomous-team/...` paths at import time from a
root derived from their own file. Those paths now resolve at use, through
root(), so importing a module never fails on a broken project.

  layout 2     fx_paths.require_project_root(): raises where the project is
               needed (no project, a malformed engine-install.json, ...).
  layout 1     fx_paths.project_root(); with no project at all (a cwd outside
               any git repo) the engine dir, which in layout 1 is the project.
"""
from __future__ import annotations

from pathlib import Path

from backend import fx_paths


def root() -> str:
    if fx_paths.layout() == 2:  # layout() raises a recorded project-side error
        return fx_paths.require_project_root()
    found = fx_paths.project_root()
    return found if found is not None else fx_paths.engine_dir()


def main_root() -> str:
    """The main checkout of the project: the one a linked worktree was made from.

    Layout 1 keeps answering what backend.repo_root.main_repo_root() always
    answered (anchored at the engine file, honouring AUTONOMOUS_TEAM_REPO_ROOT).
    Layout 2 raises like root(), and otherwise walks the project root's shared
    git dir.
    """
    from backend import repo_root as _rr  # local: repo_root has no fx_paths dependency

    if fx_paths.layout() == 2:
        return str(_rr._main_repo_root_from(Path(fx_paths.require_project_root())))
    return str(_rr.main_repo_root())
