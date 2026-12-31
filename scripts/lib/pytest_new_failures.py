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
a test that passed on the base is missing although its file was not removed).

--copy-untracked puts the tree's untracked files (not the ignored ones) into a
copy of one of its commits. Nothing the copy already has is overwritten.
"""
from __future__ import annotations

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
        source, target = os.path.join(tree, name.rstrip("/")), os.path.join(copy, name.rstrip("/"))
        if os.path.lexists(target) or within(top, os.path.realpath(source)):
            continue  # the commit's own file stays; the copy never goes into itself
        if not within(os.path.realpath(os.path.dirname(target)), top):
            continue  # a folder of the commit that is a link leading elsewhere
        os.makedirs(os.path.dirname(target), exist_ok=True)
        if os.path.islink(source):
            os.symlink(os.readlink(source), target)
        elif os.path.isdir(source):
            shutil.copytree(source, target, symlinks=True)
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
    not_run = sorted(ident for ident, file in base[1].items() if ident not in pr[2] and file not in removed)
    found = {"pr_failing": len(pr[0]), "base_failing": len(base[0]),
             "new_failures_count": len(new), "new_failures": new[:50]}
    if not_run:
        found.update({"reason": "incomplete", "of": "pr",
                      "not_run_count": len(not_run), "not_run": not_run[:50]})
    print(json.dumps(found))
    return 1 if new else 2 if not_run else 0


if __name__ == "__main__":
    if sys.argv[1:2] == ["--copy-untracked"]:
        sys.exit(copy_untracked(*sys.argv[2:4]))
    sys.exit(main(*sys.argv[1:7]))
