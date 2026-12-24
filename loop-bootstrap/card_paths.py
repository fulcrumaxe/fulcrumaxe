#!/usr/bin/env python3
"""Layout 2: make the engine paths in installed cards and commands the installed ones.

    python3 -I card_paths.py <engine-source> <engine-rel> <file>...

The texts name engine files where layout 1 has them (scripts/x.sh). A name is
rewritten only when the engine really has that file or folder, so a project's
own path, a made-up example and a file the engine does not ship stay as they
are. "$ENGINE_ROOT/..." is the engine checkout, not the project, and any path
already under another folder is left alone. Running it twice changes nothing.
"""
from __future__ import annotations

import os
import re
import sys

PATH = re.compile(
    r"(?<![\w./-])(?P<lead>\./|\$\{?(?!ENGINE_ROOT\b)\w+\}?/)?"
    r"(?P<path>(?:scripts|hooks|fx_engine|templates)/[A-Za-z0-9_][A-Za-z0-9_./-]*)"
)


def rewrite(text: str, source: str, engine_rel: str) -> str:
    def one(m: re.Match) -> str:
        path = os.path.join(source, m["path"].rstrip(".-/"))
        # fx_engine/redaction.redact names a function in redaction.py.
        if not os.path.exists(path) and not os.path.isfile(os.path.splitext(path)[0] + ".py"):
            return m[0]
        lead = "" if m["lead"] == "./" else m["lead"] or ""
        return f"{lead}{engine_rel}/{m['path']}"

    return PATH.sub(one, text)


def main(argv: list[str]) -> int:
    source, engine_rel, files = argv[0], argv[1], argv[2:]
    for name in files:
        if os.path.islink(name):
            continue
        with open(name, encoding="utf-8") as fh:
            old = fh.read()
        new = rewrite(old, source, engine_rel)
        if new != old:
            with open(name, "w", encoding="utf-8") as fh:
                fh.write(new)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
