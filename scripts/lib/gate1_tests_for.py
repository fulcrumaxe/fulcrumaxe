#!/usr/bin/env python3
"""Print the test files that belong to one Python file of the engine.

Usage: gate1_tests_for.py TREE FILE

A Python test belongs to FILE when it imports the module or is test_<name>.py. A
shell suite in tests/ belongs to it when it runs the file with python. Nothing
else counts, not even a test that loads the file by its path: in doubt the change
stays unrouted, so a run is never green for a test that does not touch the file.
"""
from __future__ import annotations

import ast
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath


def is_test(path: str) -> bool:
    parts = PurePosixPath(path).parts
    name = parts[-1]
    return name.endswith(".py") and (name.startswith("test_") or name.endswith("_test.py")) \
        and "fixtures" not in parts


class _Module:
    def __init__(self, changed: str, files: list[str]):
        path = PurePosixPath(changed)
        self.name, self.stem, self.parent = path.name, path.stem, path.parent.name
        self.parts = [*path.parts[:-1], path.stem]
        # With a second file of the same name, the bare name says nothing.
        self.only = sum(PurePosixPath(f).name == path.name and not is_test(f) for f in files) <= 1

    def imported_as(self, dotted: str) -> bool:
        parts = dotted.split(".")
        return parts == self.parts[-len(parts):] and (len(parts) > 1 or self.only)


def _python_test_belongs(source: str, path: str, module: _Module) -> bool:
    named = module.stem.replace("-", "_")
    if module.only and PurePosixPath(path).name in (f"test_{named}.py", f"{named}_test.py"):
        return True
    if module.stem not in source:
        return False
    try:
        tree = ast.parse(source)
    except (SyntaxError, ValueError):
        return False
    for node in ast.walk(tree):
        names = []
        if isinstance(node, ast.Import):
            names = [alias.name for alias in node.names]
        elif isinstance(node, ast.ImportFrom) and not node.level and node.module:
            names = [node.module, *(f"{node.module}.{alias.name}" for alias in node.names)]
        elif isinstance(node, ast.Call) and node.args and isinstance(node.args[0], ast.Constant) \
                and getattr(node.func, "attr", getattr(node.func, "id", "")) in ("import_module", "importorskip"):
            names = [str(node.args[0].value)]
        if any(module.imported_as(name) for name in names):
            return True
    return False


def _shell_suite_runs_it(source: str, module: _Module) -> bool:
    lines, until = [], None
    for line in source.splitlines():
        if until:
            until = None if line.strip() == until else until
            continue
        if line.lstrip().startswith("#"):
            continue
        here = re.search(r"(?<!<)<<-?\s*[\"']?(\w+)", line)
        until = here.group(1) if here else None
        lines.append(line)
    python = (r"(?:^|[;&|({]|\b(?:if|then|else|do)\s|!\s|\btimeout\s+\S+)\s*(?:\w+=\S*\s+)*"
              r"python3?\s+(?:-[IBEsuO]+\s+)*[\"']?")
    ends = rf"(?<![\w.-]){re.escape(module.name)}(?![\w.])"
    if not module.only:
        ends = rf"{re.escape(module.parent)}/{re.escape(module.name)}(?![\w.])"
    held = [m.group(1) for line in lines
            for m in [re.match(rf"\s*(?:local\s+|export\s+)?(\w+)=[\"']?[^\s\"';]*{ends}", line)] if m]
    ran = [rf"{python}[^\s\"';|]*{ends}", *(rf"{python}\$\{{?{name}\b" for name in held)]
    return any(re.search(pattern, line) for pattern in ran for line in lines)


def tests_for(tree: Path, changed: str) -> list[str]:
    listed = subprocess.run(["git", "-C", str(tree), "ls-files", "-z", "--", "*.py", "tests/*.sh"],
                            capture_output=True, text=True, check=True).stdout
    # A name pytest or a shell would read as something else is never handed on.
    files = [f for f in listed.split("\0")
             if f and not f.startswith(("-", "!")) and "::" not in f and f.isprintable()]
    module = _Module(changed, files)
    if module.stem in ("__init__", "__main__", "conftest"):
        return []
    found = []
    for path in files:
        shell = path.endswith(".sh") and path.count("/") == 1
        if not (shell or is_test(path)) or not (tree / path).is_file():
            continue
        source = (tree / path).read_text(encoding="utf-8", errors="replace")
        if (_shell_suite_runs_it(source, module) if shell else _python_test_belongs(source, path, module)):
            found.append(path)
    return found


if __name__ == "__main__":
    for line in tests_for(Path(sys.argv[1]), sys.argv[2]):
        print(line)
