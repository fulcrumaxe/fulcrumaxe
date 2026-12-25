"""The engine's own text, with the paths a layout 2 project has.

Agent cards, command docs and prompt templates name engine files where layout 1
has them (scripts/x.sh); layout 2 keeps them under .fulcrumaxe/engine/. This is
the one rule for rewriting them, used on the prompt (project_paths.engine_refs)
and by the installer (loop-bootstrap/card_paths.py).

Only ever give it text the engine ships. A person's task, a Spec, a note added
to a card: there scripts/x.sh means the person's own file.
"""
from __future__ import annotations

import os
import re

# A name on its own, behind ./, or behind a variable that holds the project's root.
# Behind anything else ($HOME, $TMPDIR, $ENGINE_ROOT, another folder, the
# "<ref>:" of git show) it is some other file and is left alone.
_PATH = re.compile(
    r"(?<![\w./:-])(?P<lead>\./|\$\{?(?:AGENT_REPO_ROOT|CLAUDE_PROJECT_DIR|OP_ROOT|REPO_ROOT)\}?/)?"
    r"(?P<path>(?:scripts|hooks|fx_engine|templates)/[A-Za-z0-9_][A-Za-z0-9_./-]*)"
)
# The engine's own commands, which layout 2 installs with an fx- name. Behind a
# word, a path or a variable it is part of an address or a file, not a command.
_COMMAND = re.compile(r"(?<![\w./~}>-])/(start-the-day|coldstart|update)(?![\w/-]|\.\w)")


def installed_paths(text: str, engine_source: str, engine_rel: str) -> str:
    """Put *engine_rel* in front of every name *engine_source* really has, and
    give the engine's commands the names layout 2 installs them under.

    A made-up example and a file the engine does not ship stay as they are.
    Running it twice changes nothing.
    """
    def place(m: "re.Match[str]") -> str:
        path = os.path.join(engine_source, m["path"].rstrip(".-/"))
        # fx_engine/redaction.redact names a function in redaction.py.
        if not os.path.exists(path) and not os.path.isfile(os.path.splitext(path)[0] + ".py"):
            return m[0]
        lead = "" if m["lead"] == "./" else m["lead"] or ""
        return f"{lead}{engine_rel}/{m['path']}"

    return _COMMAND.sub(r"/fx-\1", _PATH.sub(place, text))
