"""The project files that decide what runs on your computer: the engine's config,
and every file or folder it names as a hook, router, scan or ledger.

The caller finds the project (the shared resolver) and hands over its config
file. As a script: guarded_files.py <config file> with the routing list on stdin
prints the changed files that are guarded, one line, or nothing.
"""

import json
import os
import posixpath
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


def main():
    guarded = Guarded(sys.argv[1])
    changed = [posixpath.normpath(e["file"]) for e in json.load(sys.stdin) if e.get("file")]
    found = [path for path in changed if path in guarded]
    if found:
        print(json.dumps(found))


if __name__ == "__main__":
    main()
