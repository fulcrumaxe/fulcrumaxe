#!/usr/bin/env python3
"""Print the test files that belong to one Python file of the engine.

Usage: gate1_tests_for.py TREE FILE   (the pull request's changed files on stdin)

A test file belongs to FILE when it is called test_<name>.py, names <name>.py, or
imports <name>. A module that tests reach only through another one is not found:
run-pr-tests.sh then leaves the change unrouted. A test listed in LEFT_OUT is
printed with a leading "!": the targeted run does not include it.
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path, PurePosixPath

# Names every folder has; a match on them says nothing about one file.
_NO_NAME = {"__init__", "__main__", "conftest"}

# (changed file, test file) -> the changes that bring the test back into the run.
# tests/test_migrate_layout.py names the hook's path while checking a migration and
# takes about nine of the ten minutes of hooks/sandbox.py's tests, past the bound
# on a slower machine. The whole suite runs it after the merge.
LEFT_OUT = {
    ("hooks/sandbox.py", "tests/test_migrate_layout.py"):
        ("loop-bootstrap/", "scripts/update-apply.sh", "tests/test_migrate_layout.py"),
}


def left_out(changed_file: str, test: str, all_changed: list[str]) -> bool:
    brought_back = LEFT_OUT.get((changed_file, test))
    return brought_back is not None and not any(
        path.startswith(brought_back) for path in all_changed)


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
    changed = sys.stdin.read().splitlines()
    for line in tests_for(Path(sys.argv[1]), sys.argv[2]):
        print(f"!{line}" if left_out(sys.argv[2], line, changed) else line)
