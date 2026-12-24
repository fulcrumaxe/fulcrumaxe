"""Which state folder to use when AUTONOMOUS_TEAM_STATE_DIR is not set.

Layout 1: the old default in the home folder, unchanged.

Layout 2 (<project>/.fulcrumaxe/engine): only the folder the project's own
.autonomous-team/project.json names. There is no home-folder default: it is
shared by every project on the computer, so one project would write into
another's records. Which project is decided by where this file is installed,
never by the current directory or an environment variable.
"""
from __future__ import annotations

import json
import os
from pathlib import Path

ENGINE_ROOT = Path(__file__).resolve().parent.parent


class NoStateDirError(RuntimeError):
    """A layout 2 project has no state folder configured."""


def installed_in_project() -> bool:
    return ENGINE_ROOT.name == "engine" and ENGINE_ROOT.parent.name == ".fulcrumaxe"


def project_config() -> Path:
    """The project.json of the project's main checkout (layout 2)."""
    from fx_engine import project_paths  # local: keeps this module importable alone

    return Path(project_paths.trusted_main_root()) / ".autonomous-team" / "project.json"


def configured() -> Path | None:
    """The absolute state_dir the project names, or None."""
    try:
        value = json.loads(project_config().read_text(encoding="utf-8")).get("state_dir")
    except (OSError, ValueError, AttributeError):
        return None
    if not isinstance(value, str) or not value.strip():
        return None
    path = Path(os.path.expanduser(value))
    return path if path.is_absolute() else None


def default(legacy: Path) -> Path | None:
    """*legacy* in layout 1; in layout 2 the project's folder, or None."""
    return configured() if installed_in_project() else legacy


def inside(legacy: Path, name: str) -> Path:
    """For records kept in the home folder outside the state folder: *legacy* in
    layout 1; in layout 2 <state folder>/<name>, or a path nothing can be made
    under when there is no state folder."""
    if not installed_in_project():
        return legacy
    env = os.environ.get("AUTONOMOUS_TEAM_STATE_DIR")
    state = Path(env) if env else configured()
    return state / name if state else Path(os.devnull)


def require(legacy: Path) -> Path:
    found = default(legacy)
    if found is None:
        raise NoStateDirError(
            f'no state folder for this project: add "state_dir" (an absolute path) to {project_config()}, '
            "or run coldstart, or set AUTONOMOUS_TEAM_STATE_DIR"
        )
    return found
