"""A short, stable name part for one project.

Everything a project puts in a place the whole computer shares (/tmp, tmux
session names, systemd units) carries it, so two projects with the engine never
take each other's. It is derived from the project's main checkout, the path
state_owner.py records as a state folder's owner: every worktree of a project
gives the same key, two names that differ only in case or in "/" and "-" give
different ones, and a moved project gets a new one.

    python3 project_key.py          # this engine's project: <folder name>-<8 hex>
    python3 project_key.py root     # the main checkout it is derived from
    python3 project_key.py dir      # its runtime folder (created; refused if not safely ours)
"""
from __future__ import annotations

import hashlib
import os
import re
import stat
import sys
from pathlib import Path

if __package__ in (None, ""):
    # Run as a file, by the shell helpers: this engine's own modules, whatever a
    # PYTHONPATH left in the shell names.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fx_engine import project_paths, state_owner  # noqa: E402


def project_root() -> str:
    """The main checkout of the project this engine is installed in, told by where
    its files are: never by the current directory or the environment."""
    return state_owner.main_checkout(str(project_paths.install_root()))


def key(project: str | None = None) -> str:
    root = state_owner.main_checkout(os.path.realpath(project)) if project else project_root()
    # Letters, digits and "-" only: tmux refuses "." and ":" in a session name.
    label = re.sub(r"[^A-Za-z0-9]+", "-", os.path.basename(root)).strip("-")[:20] or "project"
    return f"{label}-{hashlib.sha256(os.fsencode(root)).hexdigest()[:8]}"


class RuntimeDirError(RuntimeError):
    """The folder for runtime files is not safely ours."""


def _top() -> str:
    """One folder per user. A cron run has no XDG_RUNTIME_DIR, so the usual place
    it names is tried as well: the run and a shell must arrive at the same one.
    Without it, a folder in the home: in /tmp anybody could take the name first."""
    base = os.environ.get("XDG_RUNTIME_DIR") or f"/run/user/{os.getuid()}"
    if os.path.isabs(base):
        try:
            found = os.stat(base)
        except OSError:
            pass
        else:
            if stat.S_ISDIR(found.st_mode) and found.st_uid == os.getuid() and not found.st_mode & 0o022:
                return os.path.join(base, "fulcrumaxe")
    return os.path.join(os.path.expanduser("~"), ".fulcrumaxe-run")


def runtime_path(name: str) -> str:
    """Where this project's runtime file *name* lives. Creates and checks nothing."""
    return os.path.join(_top(), key(), name)


def _own_folder(folder: str) -> None:
    try:
        os.mkdir(folder, 0o700)
    except FileExistsError:
        pass
    except OSError as exc:
        raise RuntimeDirError(f"cannot create {folder}: {exc}") from exc
    found = os.lstat(folder)  # a link is not followed
    if not stat.S_ISDIR(found.st_mode) or found.st_uid != os.getuid() or found.st_mode & 0o022:
        raise RuntimeDirError(f"{folder} is not a folder of yours that only you can write to, "
                              "so nothing is put there; remove it and run again")
    if found.st_mode & 0o077:
        os.chmod(folder, 0o700)


def runtime_dir() -> str:
    """This project's folder for pipes, locks, caches and logs, created mode 0700."""
    project = os.path.join(_top(), key())
    for folder in (os.path.dirname(project), project):
        _own_folder(folder)
    return project


def is_own_fifo(path: str) -> bool:
    try:
        found = os.lstat(path)
    except OSError:
        return False
    return stat.S_ISFIFO(found.st_mode) and found.st_uid == os.getuid()


def main(argv: list[str]) -> int:
    if argv == ["dir"]:
        try:
            print(runtime_dir())
        except RuntimeDirError as exc:
            print(exc, file=sys.stderr)
            return 1
        return 0
    print(project_root() if argv == ["root"] else key())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
