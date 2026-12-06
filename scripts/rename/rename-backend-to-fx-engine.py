#!/usr/bin/env python3
"""Codemod: rename the engine's Python package `backend` to `fx_engine`.

Deterministic and re-runnable. Run it from the root of a clean checkout of the
engine at the pre-rename commit:

    python3 scripts/rename/rename-backend-to-fx-engine.py --apply

Then a diff of the working tree against the PR head must be empty. Without
--apply it only lists the files it would rewrite.

Steps, in order:
  1. rewrite text in tracked files, only in the forms listed in build_rules();
  2. move the package directory backend/ to fx_engine/;
  3. regenerate docs/dev/repo-root-classification.md and engine/manifest.json.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

OLD, NEW = "backend", "fx_engine"
# Files that describe the rename itself are never rewritten.
SELF = {
    "scripts/rename/rename-backend-to-fx-engine.py",
    "scripts/rename/check-fx-engine-rename.py",
    "scripts/rename/fx-engine-rename-allowlist.json",
}
# Workflow files are left alone: their only mentions are comments and a step
# name, and a PR that edits .github/workflows needs separate sign-off.
SKIP_PREFIXES = (".github/workflows/",)
# `backend` must not be the tail of a longer name (ts-backend, my_backend,
# x.backend); a path component after a slash is fine.
B = r"(?:(?<![A-Za-z0-9_.\-])|(?<=\\n)|(?<=\\t))"


def build_rules():
    return [
        # path component with a slash after it: backend/  (not tests/backend/,
        # not ts-backend/)
        re.compile(B + r"(?<!tests/)" + OLD + r"(?=/)"),
        # last path component: $ROOT/backend" or /backend or ./backend
        re.compile(r"(?<=/)(?<!tests/)" + OLD + r"(?=[\"'`)\]}\s:,;]|$)"),
        # dotted module path: backend.server, backend.<name>, backend.{name},
        # backend.${mod}, backend.* -- but not a file such as tui/src/backend.ts
        re.compile(B + OLD + r"(?=\.(?:[A-Za-z_*{<$]))(?!\.(?:ts|tsx|js|jsx|json|md|sh|ya?ml|txt|toml)\b)"),
        # backend\.server in a regular expression
        re.compile(B + OLD + r"(?=\\\.)"),
        # from backend import x / import backend / "from backend..." in a comment
        re.compile(r"(?<=from )" + OLD + r"(?![\w-])"),
        re.compile(r"(?<=import )" + OLD + r"(?![\w-])"),
        # python -m backend, and the same inside a regular expression
        re.compile(r"(?<=-m )" + OLD + r"(?![\w-])"),
        re.compile(r"(?<=-m\\s\+)" + OLD + r"(?![\w-])"),
        # a quoted path segment or package name: "backend" / 'backend'
        re.compile(r"(?<=[\"'])" + OLD + r"(?=[\"'])"),
        # pieces of regular expressions: from\s+backend\s+import, backend[./]x,
        # (backend\.)?x
        re.compile(r"(?<=from\\s\+)" + OLD + r"(?=\\s\+import\b)"),
        re.compile(B + OLD + r"(?=\[(?:\./|/\\\\)\])"),
        re.compile(r"(?<=\()" + OLD + r"(?=\\\.\))"),
        # a quoted dotted prefix: startswith("backend.")
        re.compile(r"(?<=[\"'])" + OLD + r"(?=\.[\"'])"),
        # a list of engine directories: "backend scripts hooks", "(backend|scripts)"
        re.compile(B + OLD + r"(?= (?:scripts|hooks|dashboard|tui|templates|loop-bootstrap)\b)"),
        re.compile(r"(?<=[(|])" + OLD + r"(?=\|)"),
        re.compile(r"(?<=\|)" + OLD + r"(?=\))"),
        re.compile(r"(?<=\(\?:)" + OLD + r"(?=\|)"),
        # the package named in backticks inside comments and docstrings
        re.compile(r"(?<=resolves `)" + OLD + r"(?=`)"),
        re.compile(r"(?<=Make `)" + OLD + r"(?=`)"),
        re.compile(r"(?<=where `)" + OLD + r"(?=`)"),
        re.compile(r"(?<=so `)" + OLD + r"(?=` package)"),
        re.compile(r"(?<=the `)" + OLD + r"(?=` package)"),
        re.compile(r"(?<=\s`)" + OLD + r"(?=` is a namespace package)"),
        re.compile(r"(?<=\s``)" + OLD + r"(?=`` has no)"),
        re.compile(r"(?<=\s`)" + OLD + r"(?=` package)"),
        # a shell option or variable that names the package directory
        re.compile(r"(?<=--cov=)" + OLD + r"\b"),
        re.compile(r"(?<=^source = )" + OLD + r"$", re.M),
    ]


def tracked(root: Path):
    out = subprocess.run(["git", "ls-files", "-z"], cwd=root, check=True,
                         capture_output=True).stdout.decode()
    return [f for f in out.split("\0") if f]


def rewrite(text: str, rules) -> str:
    for rx in rules:
        text = rx.sub(NEW, text)
    return text


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--apply", action="store_true")
    ap.add_argument("--root", default=".")
    a = ap.parse_args()
    root = Path(a.root).resolve()
    if not (root / OLD).is_dir():
        print(f"no {OLD}/ directory: already renamed?", file=sys.stderr)
        return 2
    rules = build_rules()
    changed = []
    for f in tracked(root):
        if f in SELF or f.startswith(SKIP_PREFIXES):
            continue
        p = root / f
        if not p.is_file() or p.is_symlink():
            continue
        try:
            t = p.read_bytes().decode("utf-8")
        except UnicodeDecodeError:
            continue
        n = rewrite(t, rules)
        if n != t:
            changed.append(f)
            if a.apply:
                p.write_bytes(n.encode("utf-8"))
    if not a.apply:
        print("\n".join(changed))
        print(f"{len(changed)} files would change", file=sys.stderr)
        return 0
    subprocess.run(["git", "mv", OLD, NEW], cwd=root, check=True)
    # Regenerate the two generated files that embed paths or file hashes.
    for tool in (["scripts/ci/repo-root-classify.py", "--write"],
                 ["scripts/engine-sync/manifest.py", "generate"]):
        if (root / tool[0]).exists():
            subprocess.run([sys.executable] + tool, cwd=root, check=True,
                           stdout=subprocess.DEVNULL)
    print(f"rewrote {len(changed)} files, moved {OLD}/ to {NEW}/")
    return 0


if __name__ == "__main__":
    sys.exit(main())
