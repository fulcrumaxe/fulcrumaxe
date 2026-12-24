"""fx_engine/project_paths.py -- the root that project-side paths hang from.

Mixed modules used to build `.autonomous-team/...` paths at import time from a
root derived from their own file. Those paths now resolve at use, through
root(), so importing a module never fails on a broken project.

  layout 2     fx_paths.require_project_root(): raises where the project is
               needed (no project, a malformed engine-install.json, ...).
  layout 1     fx_paths.project_root(); with no project at all (a cwd outside
               any git repo) the engine dir, which in layout 1 is the project.
"""
from __future__ import annotations

import re
from pathlib import Path

from fx_engine import fx_paths


def root() -> str:
    if fx_paths.layout() == 2:  # layout() raises a recorded project-side error
        return fx_paths.require_project_root()
    found = fx_paths.project_root()
    return found if found is not None else fx_paths.engine_dir()


def main_root() -> str:
    """The main checkout of the project: the one a linked worktree was made from.

    Layout 1 keeps answering what fx_engine.repo_root.main_repo_root() always
    answered (anchored at the engine file, honouring AUTONOMOUS_TEAM_REPO_ROOT).
    Layout 2 raises like root(), and otherwise walks the project root's shared
    git dir.
    """
    from fx_engine import repo_root as _rr  # local: repo_root has no fx_paths dependency

    if fx_paths.layout() == 2:
        return str(_rr._main_repo_root_from(Path(fx_paths.require_project_root())))
    return str(_rr.main_repo_root())


def install_root() -> Path:
    """The project this engine is installed in, told by where its files are.

    Reads neither the current directory nor the environment, and never raises:
    safe at import, and a repository nested inside the project cannot stand in
    for it. Layout 2 is <root>/.fulcrumaxe/engine; otherwise the engine's own tree.
    """
    engine = Path(fx_paths._LIB_ENGINE)
    if engine.name == "engine" and engine.parent.name == ".fulcrumaxe":
        return engine.parent.parent
    return engine


# A name on its own, or after the variable the cards use for the checkout.
_ENGINE_REF = re.compile(
    r"(?:(?<=\$AGENT_REPO_ROOT/)|(?<![\w./-]))((?:scripts|hooks|fx_engine)/[\w./-]*\w\.(?:sh|py))\b"
)


def engine_refs(text: str) -> str:
    """Write the engine's own files in *text* as a layout 2 project sees them.

    Agent cards and templates name scripts/x.sh, which is where layout 1 has it.
    In layout 2 it is under .fulcrumaxe/engine/. Only a name that is a file of
    the engine and not of the project is rewritten, so the project's own
    scripts/ keep their names.
    """
    fx_paths.layout()  # a broken project, or another project's, is refused here
    engine, project = Path(fx_paths._LIB_ENGINE), install_root()
    if engine == project:
        return text
    prefix = engine.relative_to(project).as_posix()

    def place(m: "re.Match[str]") -> str:
        ref = m.group(1)
        if (engine / ref).is_file() and not (project / ref).exists():
            return f"{prefix}/{ref}"
        return ref

    return _ENGINE_REF.sub(place, text)


def trusted_main_root() -> str:
    """The main checkout for authorisation inputs (maintainer allowlist, ...).

    Reads no environment variable and not the cwd: AUTONOMOUS_TEAM_REPO_ROOT,
    FX_PROJECT_ROOT, FX_LAYOUT and FX_ENGINE_DIR cannot move it. It hangs off
    where this library is installed. A layout-2 install (<root>/.fulcrumaxe/
    engine) answers <root>'s main checkout; anything else answers the main
    checkout of the engine tree's own git work tree (repo_root's env-immune floor).
    """
    from fx_engine import repo_root as _rr  # local: repo_root has no fx_paths dependency

    engine = Path(fx_paths._LIB_ENGINE)
    if engine.name == "engine" and engine.parent.name == ".fulcrumaxe":
        return str(_rr._main_repo_root_from(engine.parent.parent))
    return str(_rr._derive_main_repo_root())
