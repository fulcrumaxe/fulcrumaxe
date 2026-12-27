"""Keep the engine's state folder private to the person who runs it.

    python3 state_mode.py <state dir>

A folder made here gets mode 0700 whatever the umask says. A folder that already
exists is tightened only when it is clearly the engine's own: it has one of the
engine's folder names, it holds what the engine puts there, it is a real folder
(not a link) and it belongs to this user. Anything else keeps the mode it has.

Standard library only: the shell setup scripts run this file directly.
"""

from __future__ import annotations

import os
import re
import sys

# ~/.autonomous-forever-state, and coldstart's ~/.<project name>-state
_ENGINE_NAME = re.compile(r"\..+-state")
_ENGINE_MARKS = ("owner-project", "blackboard")


def ensure(path: str | os.PathLike[str]) -> None:
    """``mkdir -p`` for the state folder, leaving it 0700 where it is the engine's."""
    path = os.fspath(path).rstrip("/") or "/"  # "link/" would be followed
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        if not os.path.isdir(path):
            raise
        _tighten(path)
    else:
        os.chmod(path, 0o700)  # an unusual umask can take the owner's own bits away


def _tighten(path: str) -> None:
    """Never fails: a mode that cannot be changed is not a reason to stop."""
    if not _ENGINE_NAME.fullmatch(os.path.basename(path)):
        return
    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        return  # a link, or not ours to open
    try:
        info = os.fstat(fd)
        if info.st_uid == os.getuid() and any(mark in os.listdir(fd) for mark in _ENGINE_MARKS):
            os.fchmod(fd, 0o700)
    except OSError:
        pass
    finally:
        os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not sys.argv[1]:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    ensure(sys.argv[1])
