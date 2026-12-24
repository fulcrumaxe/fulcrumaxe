#!/usr/bin/env python3
"""No listing of variable names through bash's completion builtin.

A bash built without programmable completion (the plain Nix one) has no such
builtin. The call fails, the list comes out empty, and whatever was meant to be
removed stays: tokens in a test run, keys in a started agent. Use "${!PREFIX@}"
in pure bash, or let python3 read os.environ and refuse when that fails.

Scans every file under scripts/, hooks/ and loop-bootstrap/, comments included.
Usage: no-compgen-names-guard.py [root]
"""
import re
import sys
from pathlib import Path

DIRS = ("scripts", "hooks", "loop-bootstrap")
# The builtin with -e, -v, or the long -A forms of the same two lists.
BAD = re.compile(r"\bcomp" r"gen\b[^|;&)\n]*?\s(?:-[a-zA-Z]*[ev]\b|-A[ =]*(?:export|variable)\b)")


def main() -> int:
    root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[2]
    found, scanned = [], 0
    for name in DIRS:
        for path in sorted((root / name).rglob("*")):
            if not path.is_file() or {"node_modules", "__pycache__"} & set(path.parts):
                continue
            scanned += 1
            for number, line in enumerate(path.read_text(errors="ignore").splitlines(), 1):
                if BAD.search(line):
                    found.append(f"{path.relative_to(root)}:{number}: {line.strip()}")
    if not scanned:
        print(f"no-compgen-names-guard: nothing to scan under {root}", file=sys.stderr)
        return 1
    if found:
        print("Variable names are listed with a builtin that not every bash has:", file=sys.stderr)
        print("\n".join(found), file=sys.stderr)
        return 1
    print(f"no-compgen-names-guard: OK ({scanned} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
