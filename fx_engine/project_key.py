"""A short, stable name part for one project.

Everything a project puts in a place the whole computer shares (/tmp, tmux
session names, systemd units) carries it, so two projects with the engine never
take each other's. It is derived from the project's main checkout, the path
state_owner.py records as a state folder's owner: every worktree of a project
gives the same key, two names that differ only in case or in "/" and "-" give
different ones, and a moved project gets a new one.

    python3 project_key.py          # this engine's project: <folder name>-<8 hex>
    python3 project_key.py root     # the main checkout it is derived from
"""
from __future__ import annotations

import hashlib
import os
import re
import sys
from pathlib import Path

try:
    from fx_engine import state_owner
except ImportError:  # run as a file
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fx_engine import state_owner

ENGINE_ROOT = Path(__file__).resolve().parent.parent


def project_root() -> str:
    """The main checkout of the project this engine is installed in, told by where
    its files are: never by the current directory or the environment."""
    engine = ENGINE_ROOT
    installed = engine.name == "engine" and engine.parent.name == ".fulcrumaxe"
    return state_owner.main_checkout(str(engine.parent.parent if installed else engine))


def key(project: str | None = None) -> str:
    root = state_owner.main_checkout(os.path.realpath(project)) if project else project_root()
    # Letters, digits and "-" only: tmux refuses "." and ":" in a session name.
    label = re.sub(r"[^A-Za-z0-9]+", "-", os.path.basename(root)).strip("-")[:20] or "project"
    return f"{label}-{hashlib.sha256(os.fsencode(root)).hexdigest()[:8]}"


def tmp_path(stem: str, suffix: str = "") -> str:
    """/tmp/<stem>-<key><suffix>. /tmp, not $TMPDIR: a timer or cron run and a
    shell have different ones, and both must arrive at the same name."""
    return f"/tmp/{stem}-{key()}{suffix}"


if __name__ == "__main__":
    print(project_root() if sys.argv[1:] == ["root"] else key())
