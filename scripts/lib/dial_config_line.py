#!/usr/bin/env python3
"""Start of the day: a lower dial somebody chose that the spawn check does not use.

config.json's dials section is not what the spawn check reads. A level there
below the built-in default was chosen by somebody (files written whole by an
earlier set hold the defaults), so say when the level in use is higher than it.
Nothing is changed here.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from fx_engine import project_paths  # noqa: E402


def line(config_path: Path) -> str:
    """The line to print, "" when there is nothing to say."""
    from fx_engine.dial_registry import _DEFAULT_DIALS, check, list_directives

    try:
        chosen = json.loads(config_path.read_text(encoding="utf-8"))["dials"]
        defaults = {entry["class"]: entry["level"] for entry in _DEFAULT_DIALS}
        # A later change on the dashboard or by an operator is a choice too.
        changed_since = {entry["class"] for entry in list_directives() if entry["directives"]
                         and (entry["directives"][-1].get("source") or {}).get("kind") != "interview"}
        differ = []
        for name, dial in chosen.items():
            level = dial.get("level") if isinstance(dial, dict) else None
            if name in changed_since or name not in defaults or not isinstance(level, int) or level >= defaults[name]:
                continue
            used = next((n for n in range(5, 0, -1) if check(name, n)[0]), 0)
            if level < used:
                differ.append(f"{name} {level} (in use: {used})")
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return ""
    if not differ:
        return ""
    return (f"Dials: config.json says {', '.join(differ)}. Nothing was changed. "
            "Lower the dial on the dashboard (or see \"Changing a dial yourself\" in the "
            "engine's README), or remove the entry from config.json.")


def main() -> int:
    out = line(project_paths.install_root() / ".autonomous-team" / "config.json")
    if out:
        print(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
