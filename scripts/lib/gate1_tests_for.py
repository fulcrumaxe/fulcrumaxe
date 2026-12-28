#!/usr/bin/env python3
"""Print the test files that belong to one Python file of the engine.

Usage: gate1_tests_for.py TREE FILE

A test file belongs to FILE when it is called test_<name>.py, names <name>.py, or
imports <name>. A module that tests reach only through another one is not found:
run-pr-tests.sh then leaves the change unrouted.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path, PurePosixPath

# Names every folder has; a match on them says nothing about one file.
_NO_NAME = {"__init__", "__main__", "conftest"}


def tests_for(tree: Path, changed: str) -> list[str]:
    name = PurePosixPath(changed).stem
    if name in _NO_NAME:
        return []
    module = name.replace("-", "_")
    n = re.escape(module)
    mentions = re.compile(
        rf"(?<![\w.-]){re.escape(name)}\.py\b"
        rf"|^\s*from\s+(?:[\w.]*\.)?{n}(?:\.[\w.]+)?\s+import\b"
        rf"|^\s*import\s+(?:[\w.]+\s*,\s*)*(?:[\w.]*\.)?{n}\b"
        rf"|^\s*from\s+[\w.]+\s+import\s+\(?(?:\s*\w+(?:\s+as\s+\w+)?\s*,)*\s*{n}\b"
        rf"|\b(?:scripts|hooks)(?:\.\w+)*\.{n}\b"
        rf"|(?:import_module|importorskip|spec_from_file_location)\(\s*[\"'](?:[\w.]*\.)?{n}[\"']",
        re.MULTILINE,
    )
    listed = subprocess.run(["git", "-C", str(tree), "ls-files", "-z", "--", "*.py"],
                            capture_output=True, text=True, check=True).stdout
    found = []
    for path in filter(None, listed.split("\0")):
        parts = PurePosixPath(path)
        is_test = parts.name.startswith("test_") or parts.name.endswith("_test.py")
        if not is_test or "fixtures" in parts.parts or not (tree / path).is_file():
            continue
        if parts.name in (f"test_{module}.py", f"{module}_test.py") or mentions.search(
                (tree / path).read_text(encoding="utf-8", errors="replace")):
            found.append(path)
    return found


if __name__ == "__main__":
    for line in tests_for(Path(sys.argv[1]), sys.argv[2]):
        print(line)
