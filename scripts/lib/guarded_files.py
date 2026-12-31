"""The project files that decide what runs on your computer: the engine's config,
and every file or folder it names as a hook, router, scan or ledger.

The caller finds the project (the shared resolver) and hands over its config
file. As a script: guarded_files.py <config file> [--shown] with the routing list
on stdin prints the changed files that are guarded, one line, or nothing: as JSON,
or with --shown quoted for a terminal. --shown fails when the config cannot be
read, because the answer would be incomplete.
"""

import json
import os
import posixpath
import re
import sys


class Guarded:
    def __init__(self, config_file):
        """config_file may be empty (no project, nothing guarded); an unreadable
        one leaves only itself guarded and sets readable to False."""
        self.root = posixpath.dirname(posixpath.dirname(config_file)) if config_file else ""
        self.readable = True
        own = []
        if config_file:
            own.append(posixpath.relpath(config_file, self.root))
            try:
                with open(config_file) as handle:
                    config = json.load(handle)
                named = list((config.get("project_hooks") or {}).values())
                named.append(config.get("plane_mirror_scan_hook"))
                own += [posixpath.normpath(v) for v in named if isinstance(v, str) and v]
            except (OSError, ValueError, AttributeError):
                self.readable = False
        self.files = own + [self.resolved(path) for path in own]

    def resolved(self, path):
        """Where a path of the project really leads, links followed, from its root."""
        if not self.root or not path:
            return path
        root = os.path.realpath(self.root)
        return posixpath.relpath(os.path.realpath(os.path.join(root, path)), root)

    def __contains__(self, path):
        """A guarded file, something in a guarded folder, or a folder above one."""
        return any(p == own or p.startswith(own + "/") or own.startswith(p + "/")
                   for p in (path, self.resolved(path)) if p for own in self.files)


def shown(name):
    """A file name is text a pull request chose: no control or direction marks."""
    return '"%s"' % "".join(c if c.isprintable() and c != '"' else "?" for c in name)


def is_test(path):
    """By the usual names of test files and folders, in the common languages."""
    *folders, name = path.split("/")
    if "fixtures" in folders or name.endswith((".md", ".txt", ".json", ".yml", ".yaml")):
        return False
    return bool(re.search(r"^test_.*\.py$|_(test|spec)\.[a-z]+$|\.(test|spec)\.", name)
                or {"test", "tests", "spec", "__tests__"} & set(folders))


def is_collected(path):
    """By its name, or the folder convention, a test runner picks this file up."""
    *folders, name = path.split("/")
    return is_test(path) and bool(
        re.search(r"^test_.*\.(py|sh)$|_(test|spec)\.(py|sh|go|rb|rs|exs|dart|[cm]?[jt]sx?)$"
                  r"|\.(test|spec)\.[cm]?[jt]sx?$|Tests?\.(java|kt|cs|swift|php)$", name)
        or ("tests" in folders and name.endswith(".rs"))
        or ("__tests__" in folders and re.search(r"\.[cm]?[jt]sx?$", name)))


def still_a_test(old, new):
    """Whether a test renamed from old to new is run as it was."""
    if not new or not is_test(new):
        return False
    if is_collected(old):
        return is_collected(new)
    return posixpath.splitext(new)[1] == posixpath.splitext(old)[1]


def main():
    if sys.argv[1:] == ["--removed-tests"]:
        gone = []
        for line in sys.stdin.read().split("\n"):
            old, _, new = line[2:].partition("\t")
            # A test renamed to a name its runner still collects is still there.
            if line.startswith("D:") and is_test(old) and not still_a_test(old, new):
                gone.append(shown(old))
        print(", ".join(gone))
        return
    guarded = Guarded(sys.argv[1])
    changed = [posixpath.normpath(e["file"]) for e in json.load(sys.stdin) if e.get("file")]
    found = [path for path in changed if path in guarded]
    if sys.argv[2:] == ["--shown"]:
        if not guarded.readable and os.path.exists(sys.argv[1]):
            sys.exit("guarded_files: the project's config cannot be read")
        if found:
            print(", ".join(map(shown, found)))
    elif found:
        print(json.dumps(found))


if __name__ == "__main__":
    main()
