#!/usr/bin/env python3
"""Which failing tests are new against the merge base, and which tests did not run.

    pytest_new_failures.py <pr junit xml> <base junit xml> <base exit code> \
        <repository> <base commit> <pr commit>
    pytest_new_failures.py --copy-untracked <tree> <copy>

The reports are junit_family=xunit1 (it names each test's file). For a PR run
that ended with exit 1. Prints one JSON object. Exit 0: every failing id also
fails on the base and every test that passed there ran. Exit 1: some failures
are new. Exit 2: it cannot be told (no base run, a run that did not finish, a
report that cannot be read or that names no failure although the run failed, or
a test that passed on the base is missing although the PR's commit still has
it). A test the commit no longer has is listed as removed.

--copy-untracked puts the tree's untracked files (not the ignored ones) into a
copy of one of its commits. Nothing the copy already has is overwritten.
"""
from __future__ import annotations

import ast
import json
import os
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET


def git_names(repo: str, *args: str) -> list[str]:
    out = subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True).stdout
    return [os.fsdecode(name) for name in out.split(b"\0") if name]


def within(path: str, root: str) -> bool:
    return path == root or path.startswith(root.rstrip(os.sep) + os.sep)


def copy_untracked(tree: str, copy: str) -> int:
    top = os.path.realpath(copy)
    for name in git_names(tree, "ls-files", "-z", "--others", "--exclude-standard"):
        if name.endswith("/"):
            continue  # git lists a folder only when it has a repository of its own
        source, target = os.path.join(tree, name), os.path.join(copy, name)
        if os.path.lexists(target) or within(top, os.path.realpath(source)):
            continue  # the commit's own file stays; the copy never goes into itself
        if not within(os.path.realpath(os.path.dirname(target)), top):
            continue  # a folder of the commit that is a link leading elsewhere
        os.makedirs(os.path.dirname(target), exist_ok=True)
        if os.path.islink(source):
            os.symlink(os.readlink(source), target)
        elif os.path.isfile(source):
            shutil.copy2(source, target)
    return 0


def report(path: str, code: str) -> tuple[set[str], dict[str, str], set[str]] | None:
    """(failing ids, passed id -> file, every id), or None if it cannot be trusted."""
    if code not in ("0", "1"):
        return None
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError):
        return None
    failed: set[str] = set()
    passed: dict[str, str] = {}
    ran: set[str] = set()
    for case in root.iter("testcase"):
        ident = f"{case.get('classname') or ''}::{case.get('name') or ''}"
        ran.add(ident)
        if case.find("failure") is not None or case.find("error") is not None:
            failed.add(ident)
        elif case.find("skipped") is None:
            passed[ident] = case.get("file") or ""
    return (failed, passed, ran) if (code == "0") == (not failed) else None


def bindings(body: list[ast.stmt]) -> dict[str, ast.stmt]:
    """name -> statement binding it, in one scope, also inside if/try/with/for."""
    found: dict[str, ast.stmt] = {}
    for node in body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            found[node.name] = node
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            found.update({(a.asname or a.name).split(".")[0]: node for a in node.names})
        elif isinstance(node, (ast.Assign, ast.AnnAssign)):
            targets = node.targets if isinstance(node, ast.Assign) else [node.target]
            found.update({n.id: node for t in targets for n in ast.walk(t) if isinstance(n, ast.Name)})
        else:
            for part in ("body", "orelse", "finalbody", "handlers"):
                inner = getattr(node, part, None)
                if isinstance(inner, list):
                    found.update(bindings(inner))
    return found


def no_longer_defined(repo: str, sha: str, file: str, ident: str) -> bool:
    """True only when that commit's version of the file surely lost the test.

    The file is read as a syntax tree, never imported. Anything that could still
    make the test (a base class, a star import, names made at run time, a file
    that cannot be read) answers False, so the test counts as not run.
    """
    classname, _, name = ident.partition("::")
    name = name.split("[", 1)[0]
    module = file[:-3].replace("/", ".") if file.endswith(".py") else ""
    if not module or not name.isidentifier() or not (classname + ".").startswith(module + "."):
        return False
    try:
        source = subprocess.run(["git", "-C", repo, "show", f"{sha}:{file}"], check=True, capture_output=True).stdout
        tree = ast.parse(source)
    except (OSError, subprocess.CalledProcessError, SyntaxError, ValueError):
        return False
    if any(isinstance(n, ast.Name) and n.id in ("globals", "locals", "vars", "setattr", "__getattr__")
           for n in ast.walk(tree)):
        return False
    body, inherits = tree.body, False
    for part in [p for p in classname[len(module):].split(".") if p] + [name]:
        names = bindings(body)
        if part not in names:
            return not inherits and "*" not in names
        node = names[part]
        if not isinstance(node, ast.ClassDef):
            return False
        inherits = any(not (isinstance(b, ast.Name) and b.id == "object") for b in node.bases)
        body = node.body
    return False


def main(pr_xml: str, base_xml: str, base_code: str, repo: str, base_sha: str, pr_sha: str) -> int:
    pr, base = report(pr_xml, "1"), report(base_xml, base_code)
    if pr is None or base is None:
        print(json.dumps({"reason": "incomplete", "of": "pr" if pr is None else "base"}))
        return 2
    try:
        removed = set(git_names(repo, "diff", "-z", "--name-only", "--no-renames",
                                "--diff-filter=D", base_sha, pr_sha, "--"))
    except (OSError, subprocess.CalledProcessError):
        removed = set()
    new = sorted(pr[0] - base[0])
    missing = {ident: file for ident, file in base[1].items() if ident not in pr[2]}
    gone = sorted(ident for ident, file in missing.items()
                  if file in removed or no_longer_defined(repo, pr_sha, file, ident))
    not_run = sorted(set(missing) - set(gone))
    found = {"pr_failing": len(pr[0]), "base_failing": len(base[0]),
             "new_failures_count": len(new), "new_failures": new[:50],
             "known_failures": sorted(pr[0] & base[0])[:200]}
    skipped = sorted(ident for ident in base[1] if ident in pr[2] - pr[0] - set(pr[1]))
    if skipped:
        found.update({"passed_on_base_skipped_count": len(skipped), "passed_on_base_skipped": skipped[:50]})
    if gone:
        found.update({"removed_count": len(gone), "removed": gone[:200]})
    if not_run:
        found.update({"reason": "incomplete", "of": "pr",
                      "not_run_count": len(not_run), "not_run": not_run[:50]})
    print(json.dumps(found))
    return 1 if new else 2 if not_run else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--copy-untracked"]:
        sys.exit(copy_untracked(*sys.argv[2:4]))
    sys.exit(main(*sys.argv[1:7]))
