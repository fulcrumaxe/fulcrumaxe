#!/usr/bin/env python3
"""Do the texts an installed project gives its agents name things that exist?

    python3 tests/installed_text_paths.py <installed-project> <layout> <known-list> [--list]

Reads the agent cards, command docs and protocol of an installed project. Every
engine path they name (scripts/, hooks/, fx_engine/, templates/, wiki/) must
exist relative to the project root, and in layout 2 every slash command must
carry its fx- name. Run from tests/test_install_both_layouts.sh.

Known misses are listed as `<layout> <count> <doc> <reason>`. The list only
shrinks: more misses than listed fail, and fewer fail too.
"""
from __future__ import annotations

import glob
import os
import re
import sys

# A path may be written bare, or behind ./, a variable or a <placeholder>/.
PATH = re.compile(
    r"(?:(?<![\w./-])(?:\./|\$\{?\w+\}?/|<[^<>\s]+>/)|(?<![\w./-]))"
    r"((?:\.fulcrumaxe/engine/)?(?:scripts|hooks|fx_engine|templates|wiki)/[A-Za-z0-9_][A-Za-z0-9_./-]*)"
)
MODULE = re.compile(r"(?<![\w-])-m\s+(fx_engine(?:\.[A-Za-z_]\w*)+)")
FILE_SUFFIXES = {".sh", ".py", ".md", ".json", ".ts", ".tsx", ".js", ".toml", ".yml", ".yaml", ".txt"}
COMMAND = re.compile(r"(?<![\w/.-])/(start-the-day|coldstart|update)(?![\w/.-])")


def docs(project: str, layout: int) -> list[str]:
    found = glob.glob(os.path.join(project, ".claude", "agents", "*.md"))
    found += glob.glob(os.path.join(project, ".claude", "commands", "*.md"))
    protocol = os.path.join(project, ".fulcrumaxe", "engine", "PROTOCOL.md") if layout == 2 \
        else os.path.join(project, "CLAUDE.md")
    if not found or not os.path.isfile(protocol):
        sys.exit("installed_text_paths: agent cards or protocol missing; nothing was checked")
    return sorted(found) + [protocol]


def misses(project: str, layout: int) -> tuple[dict[str, list[str]], int]:
    out: dict[str, list[str]] = {}
    checked = 0
    for doc in docs(project, layout):
        rel_doc = os.path.relpath(doc, project)
        with open(doc, encoding="utf-8") as fh:
            for n, line in enumerate(fh, 1):
                for m in PATH.finditer(line):
                    # `scripts/lane-<N>.sh` or `scripts/ci/*.py` names a pattern, not a
                    # file. `**scripts/x.sh**` is bold, and x.sh is still checked.
                    after = line[m.end():m.end() + 2]
                    if after[:1] in ("<", "{", "$") or (
                            after[:1] == "*" and (after != "**" or m.group(1)[-1] in "/-_")):
                        continue
                    path = m.group(1).rstrip(".-/")
                    checked += 1
                    full = os.path.join(project, path)
                    stem, suffix = os.path.splitext(full)
                    # `fx_engine/redaction.redact` names a function in redaction.py.
                    function = suffix and suffix not in FILE_SUFFIXES and os.path.isfile(stem + ".py")
                    if not os.path.exists(full) and not function:
                        out.setdefault(rel_doc, []).append(f"{n}: {path}")
                for m in MODULE.finditer(line):
                    parts = m.group(1).split(".")
                    checked += 1
                    full = os.path.join(project, *parts)
                    if not os.path.isfile(full + ".py") and not os.path.isdir(full):
                        out.setdefault(rel_doc, []).append(f"{n}: -m {m.group(1)}")
                if layout == 2:
                    for m in COMMAND.finditer(line):
                        out.setdefault(rel_doc, []).append(f"{n}: /{m.group(1)} (installed as /fx-{m.group(1)})")
    if not checked:
        sys.exit("installed_text_paths: no engine path found in any doc; nothing was checked")
    return out, checked


def known(path: str, layout: int) -> dict[str, int]:
    out: dict[str, int] = {}
    with open(path, encoding="utf-8") as fh:
        for n, line in enumerate(fh, 1):
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.split(maxsplit=3)
            if len(parts) != 4 or parts[0] not in ("1", "2") or not parts[1].isdigit() or int(parts[1]) < 1:
                sys.exit(f"{path}:{n}: need '<layout> <count> <doc> <reason>'")
            if int(parts[0]) == layout:
                out[parts[2]] = int(parts[1])
    return out


def main(argv: list[str]) -> int:
    project, layout, list_file = argv[0], int(argv[1]), argv[2]
    found, checked = misses(project, layout)
    if "--list" in argv:
        for doc, items in found.items():
            for item in items:
                print(f"{doc}:{item}")
        return 0
    listed = known(list_file, layout)
    failed = 0
    for doc in sorted(set(found) | set(listed)):
        have, want = len(found.get(doc, [])), listed.get(doc, 0)
        if have > want:
            failed += 1
            print(f"{doc}: {have} name(s) missing from a layout {layout} install, {want} listed:")
            for item in found[doc][:8]:
                print(f"    line {item}")
        elif have < want:
            failed += 1
            print(f"{doc}: listed with {want}, has {have}: lower or remove its line in {os.path.basename(list_file)}")
    print(f"{checked} paths checked, {sum(len(v) for v in found.values())} known misses")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
