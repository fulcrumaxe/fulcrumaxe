"""fx_engine/role_card.py -- find a role card or command file in the project.

Layout 1 installs agents as .claude/agents/<role>.md and commands as
.claude/commands/<name>.md. Layout 2 installs them as fx-<role>.md and fx-<name>.md
so they cannot collide with the project's own. Every runtime reader goes through
here: the fx- file wins when it exists, the plain name is the fallback.

Standalone on purpose (stdlib only, no _repo import): hooks and scripts import it
before any project config is known, and it must not raise on a broken project.

The project root follows fx_engine/_repo.py: from this file's own location, never
the cwd. The engine at <project>/.fulcrumaxe/engine means layout 2 and the project
is the engine dir's grandparent; any other place is layout 1, where the engine
checkout is the project. Pass ``root=`` to override (tests, spawn-agent.sh).
"""
from __future__ import annotations

import re
from pathlib import Path

_PREFIX = "fx-"
_ENGINE_ROOT = Path(__file__).resolve().parent.parent


def project_root(engine_root: Path | str | None = None) -> Path:
    eng = Path(engine_root) if engine_root is not None else _ENGINE_ROOT
    if eng.name == "engine" and eng.parent.name == ".fulcrumaxe":
        return eng.parent.parent
    return eng


def _resolve(kind: str, name: str, root: Path | str | None) -> Path:
    base = (Path(root) if root is not None else project_root()) / ".claude" / kind
    prefixed = base / f"{_PREFIX}{name}.md"
    return prefixed if prefixed.is_file() else base / f"{name}.md"


def agent_card_path(role: str, root: Path | str | None = None) -> Path:
    """.claude/agents/fx-<role>.md if it exists, else .claude/agents/<role>.md
    (returned even when absent, so the caller's own exists check decides)."""
    return _resolve("agents", role, root)


def command_path(name: str, root: Path | str | None = None) -> Path:
    """.claude/commands/fx-<name>.md if it exists, else .claude/commands/<name>.md."""
    return _resolve("commands", name, root)


def agent_cards(root: Path | str | None = None) -> dict[str, Path]:
    """role -> card path for every card installed, the fx- file winning per role."""
    base = (Path(root) if root is not None else project_root()) / ".claude" / "agents"
    found: dict[str, Path] = {}
    if not base.is_dir():
        return found
    for p in sorted(base.glob("*.md")):
        stem = p.stem
        role = stem[len(_PREFIX):] if stem.startswith(_PREFIX) else stem
        if stem.startswith(_PREFIX) or role not in found:
            found[role] = p
    return found


_REF = re.compile(r"\.claude/agents/([A-Za-z0-9][A-Za-z0-9_-]*)\.md")


def rewrite_card_refs(text: str, root: Path | str | None = None) -> str:
    """Point `.claude/agents/<role>.md` mentions at the file that is installed."""
    base = Path(root) if root is not None else project_root()

    def sub(m: "re.Match[str]") -> str:
        return f".claude/agents/{agent_card_path(m.group(1), base).name}"

    return _REF.sub(sub, text)
