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

from backend import fx_paths


def root() -> str:
    if fx_paths.layout() == 2:  # layout() raises a recorded project-side error
        return fx_paths.require_project_root()
    found = fx_paths.project_root()
    return found if found is not None else fx_paths.engine_dir()
