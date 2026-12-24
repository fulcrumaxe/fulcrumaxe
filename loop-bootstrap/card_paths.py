#!/usr/bin/env python3
"""Layout 2: give the installer's copy of a card or command the installed paths.

    python3 -I card_paths.py <engine-source> <engine-rel> <file>...

The files are rewritten in place, so name only copies of the engine's own files
made for the install or for a comparison, never a file already in the project.
The rule is fx_engine/engine_text.py, the one the prompt uses.
"""
from __future__ import annotations

import os
import sys


def main(argv: list[str]) -> int:
    source, engine_rel, files = argv[0], argv[1], argv[2:]
    sys.dont_write_bytecode = True  # importing must not write into the engine checkout
    sys.path.insert(0, source)
    from fx_engine.engine_text import installed_paths

    for name in files:
        if os.path.islink(name):
            continue
        with open(name, encoding="utf-8") as fh:
            old = fh.read()
        new = installed_paths(old, source, engine_rel)
        if new != old:
            with open(name, "w", encoding="utf-8") as fh:
                fh.write(new)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
