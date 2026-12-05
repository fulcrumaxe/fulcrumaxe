"""fx_engine/fx_paths.py -- where the engine and the project it serves live.

Two directories used to be one. In layout 1 (the legacy install) the engine's
files sit at the project root, so engine_dir() == project_root(). In layout 2
the engine lives in <root>/.fulcrumaxe/engine/ and the two differ.

Resolution (the shell twin scripts/lib/fx-paths.sh must agree, case for case):

  project_root  $FX_PROJECT_ROOT, else `git rev-parse --show-toplevel` run from
                the current directory. Neither: None (not an error);
                require_project_root() raises for callers that need it. A path
                relative to this file is never used as a guess.
  layout        $FX_LAYOUT, else the integer key "layout" in
                <root>/.autonomous-team/engine-install.json. File or key
                missing means 1. Anything but integer 1 or 2, or JSON that does
                not parse, is an error (fail closed). With no root and no
                $FX_LAYOUT it is None.
  engine_dir    $FX_ENGINE_DIR, else the tree holding this library (the parent
                of fx_engine/), whatever the current directory is. When a root
                resolves, layout 2 requires <root>/.fulcrumaxe/engine to exist
                and to be that engine dir; a mismatch is a project-side error.

Import time never fails on a project-side problem (bad FX_PROJECT_ROOT or
FX_LAYOUT, malformed engine-install.json, a missing or different layout-2
engine dir): the error is recorded, project_root() is None, and layout() and
require_project_root() raise it. Only an FX_ENGINE_DIR that is not a directory,
or an unresolvable library tree, raises from engine_dir().

Empty environment variables count as unset. Results are cached per process;
tests call _reset_for_tests().

Renamed with the package in the later backend rename step.
"""
from __future__ import annotations

import json
import os
import subprocess
from typing import Optional

_LAYOUT_FILE = os.path.join(".autonomous-team", "engine-install.json")
_ENGINE_SUBDIR = os.path.join(".fulcrumaxe", "engine")

# The engine tree that holds this library: <engine>/fx_engine/fx_paths.py.
_LIB_ENGINE = os.path.realpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))

_cache: Optional[tuple] = None


class FxPathsError(RuntimeError):
    """The layout cannot be determined safely."""


def _env(name: str) -> Optional[str]:
    return os.environ.get(name) or None


def _git_toplevel() -> Optional[str]:
    # Bytes in, os.fsdecode out: a non-UTF-8 path round-trips exactly as the
    # shell sees it. Only trailing newlines are dropped (what `$(...)` drops),
    # so a directory whose name ends in a space keeps it.
    try:
        raw = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            capture_output=True, check=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    try:
        out = os.fsdecode(raw).rstrip("\n")
    except ValueError as exc:
        raise FxPathsError("fx_paths: cannot decode the git top-level path") from exc
    return out or None


def _read_layout(root: str) -> int:
    path = os.path.join(root, _LAYOUT_FILE)
    if not os.path.exists(path):
        return 1
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        raise FxPathsError(f"fx_paths: cannot parse {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise FxPathsError(f"fx_paths: {path} is not a JSON object")
    if "layout" not in data:
        return 1
    value = data["layout"]
    if type(value) is not int or value not in (1, 2):
        raise FxPathsError(f"fx_paths: layout must be 1 or 2, got {value!r} in {path}")
    return value


def _project_side(engine: str) -> tuple:
    """(layout, root, error). Problems are returned, never raised."""
    try:
        root = None
        root_env = _env("FX_PROJECT_ROOT")
        if root_env is not None:
            if not os.path.isdir(root_env):
                raise FxPathsError(f"fx_paths: FX_PROJECT_ROOT is not a directory: {root_env}")
            root = os.path.realpath(root_env)
        else:
            top = _git_toplevel()
            if top is not None:
                root = os.path.realpath(top)

        layout = None
        layout_env = _env("FX_LAYOUT")
        if layout_env is not None:
            if layout_env not in ("1", "2"):
                raise FxPathsError(f"fx_paths: FX_LAYOUT must be 1 or 2, got {layout_env!r}")
            layout = int(layout_env)
        elif root is not None:
            layout = _read_layout(root)

        if layout == 2 and root is not None:
            expected = os.path.realpath(os.path.join(root, _ENGINE_SUBDIR))
            if not os.path.isdir(expected):
                raise FxPathsError(f"fx_paths: layout 2 but the engine directory is missing: {expected}")
            if engine != expected:
                raise FxPathsError(
                    f"fx_paths: layout 2 but the engine directory is {engine}, not {expected}")
        return layout, root, None
    except FxPathsError as exc:
        return None, None, exc


def _resolve() -> tuple:
    # Fatal: the engine itself cannot be located.
    engine_env = _env("FX_ENGINE_DIR")
    if engine_env is not None:
        if not os.path.isdir(engine_env):
            raise FxPathsError(f"fx_paths: FX_ENGINE_DIR is not a directory: {engine_env}")
        engine = os.path.realpath(engine_env)
    else:
        engine = _LIB_ENGINE
        if not os.path.isdir(engine):
            raise FxPathsError(f"fx_paths: cannot resolve the engine directory: {engine}")
    layout, root, err = _project_side(engine)
    return layout, root, engine, err


def _get() -> tuple:
    global _cache
    if _cache is not None:
        return _cache
    got = _resolve()
    if got[3] is None:  # a recorded project-side error is not cached
        _cache = got
    return got


def layout() -> Optional[int]:
    """1 or 2; None when there is no project. Raises the recorded project-side
    error (bad JSON, missing or different layout-2 engine dir, ...)."""
    got = _get()
    if got[3] is not None:
        raise got[3]
    return got[0]


def project_root() -> Optional[str]:
    """The project root, or None (no project, or a project-side problem; the
    latter is reported by require_project_root() and layout())."""
    return _get()[1]


def require_project_root() -> str:
    got = _get()
    if got[3] is not None:
        raise got[3]
    if got[1] is None:
        raise FxPathsError(
            "fx_paths: not inside a git repository and FX_PROJECT_ROOT is not set")
    return got[1]


def engine_dir() -> str:
    return _get()[2]


def _reset_for_tests() -> None:
    global _cache
    _cache = None
