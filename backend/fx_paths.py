"""backend/fx_paths.py -- where the engine and the project it serves live.

Two directories used to be one. In layout 1 (the legacy install) the engine's
files sit at the project root, so engine_dir() == project_root(). In layout 2
the engine lives in <root>/.fulcrumaxe/engine/ and the two differ.

Resolution (the shell twin scripts/lib/fx-paths.sh must agree, case for case):

  project_root  $FX_PROJECT_ROOT, else `git rev-parse --show-toplevel` run from
                the current directory. Neither: FxPathsError. A path relative to
                this file is never used as a guess.
  layout        $FX_LAYOUT, else the integer key "layout" in
                <root>/.autonomous-team/engine-install.json. File or key
                missing means 1. Anything but integer 1 or 2, or JSON that does
                not parse, is an error (fail closed).
  engine_dir    $FX_ENGINE_DIR, else <root> for layout 1 and
                <root>/.fulcrumaxe/engine for layout 2. Layout 2 requires the
                engine directory to exist.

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

_cache: Optional[tuple] = None


class FxPathsError(RuntimeError):
    """The layout cannot be determined safely."""


def _env(name: str) -> Optional[str]:
    return os.environ.get(name) or None


def _git_toplevel() -> str:
    # Bytes in, os.fsdecode out: a non-UTF-8 path round-trips exactly as the
    # shell sees it. Only trailing newlines are dropped (what `$(...)` drops),
    # so a directory whose name ends in a space keeps it.
    try:
        raw = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            capture_output=True, check=True,
        ).stdout
        out = os.fsdecode(raw).rstrip("\n")
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        raise FxPathsError(
            "fx_paths: not inside a git repository and FX_PROJECT_ROOT is not set"
        ) from exc
    if not out:
        raise FxPathsError("fx_paths: git reported no top-level directory")
    return out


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


def _resolve() -> tuple:
    root_env = _env("FX_PROJECT_ROOT")
    if root_env is not None:
        if not os.path.isdir(root_env):
            raise FxPathsError(f"fx_paths: FX_PROJECT_ROOT is not a directory: {root_env}")
        root = os.path.realpath(root_env)
    else:
        root = os.path.realpath(_git_toplevel())

    layout_env = _env("FX_LAYOUT")
    if layout_env is not None:
        if layout_env not in ("1", "2"):
            raise FxPathsError(f"fx_paths: FX_LAYOUT must be 1 or 2, got {layout_env!r}")
        layout = int(layout_env)
    else:
        layout = _read_layout(root)

    engine_env = _env("FX_ENGINE_DIR")
    if engine_env is not None:
        engine = os.path.realpath(engine_env)
    elif layout == 1:
        engine = root
    else:
        engine = os.path.realpath(os.path.join(root, _ENGINE_SUBDIR))
    if layout == 2 and not os.path.isdir(engine):
        raise FxPathsError(f"fx_paths: layout 2 but the engine directory is missing: {engine}")
    return layout, root, engine


def _get() -> tuple:
    global _cache
    if _cache is None:
        _cache = _resolve()
    return _cache


def layout() -> int:
    return _get()[0]


def project_root() -> str:
    return _get()[1]


def engine_dir() -> str:
    return _get()[2]


def _reset_for_tests() -> None:
    global _cache
    _cache = None
