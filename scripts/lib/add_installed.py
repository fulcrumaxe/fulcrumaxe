#!/usr/bin/env python3
"""Stage the files the engine's installer created, whatever ignore rules say.

    python3 scripts/lib/add_installed.py [--root PROJECT]

An ignore rule of the project's own (or one a code copy brought along) can hide
installed files from `git add -A`. The installer records what it created under
"created" in .autonomous-team/engine-files.json, each with the sha256 of what it
wrote (null for configuration that is edited afterwards). Exactly those are added
with `git add -f`, and only while each is still the file the installer wrote:
the record is an editable file and the content may have changed since (a token
put into a .mcp.json). A file that was in the project before is never recorded.

Importable: to_add(root) -> (paths, [(path, reason)]); it stages nothing.
"""
import hashlib
import json
import os
import stat
import subprocess
import sys

RECORD = "/".join((".autonomous-team", "engine-files.json"))  # always joined to a root
# The engine's own settings, edited after the install: the only names that may
# be recorded without a sha256 (root_files.py EDITED_LATER). The record is an
# editable file, so a null for any other name adds nothing.
NO_SHA_OK = {".gitignore"} | {
    "/".join((".autonomous-team", name)) for name in
    ("config.json", "project.json", "engine-install.json", "engine-files.json", "jsonl-rotation.json")}


def _refusal(root, path, digest):
    """Why this recorded path must not be added, "" if it may, None if it is gone."""
    parts = path.split("/")
    if os.path.isabs(path) or "\0" in path or any(p in ("", ".", "..") or p.lower() == ".git" for p in parts):
        return "not a plain path inside the project"
    here, mode = root, 0
    for i, part in enumerate(parts):
        here = os.path.join(here, part)
        try:
            mode = os.lstat(here).st_mode
        except OSError:
            return None
        if i < len(parts) - 1 and not stat.S_ISDIR(mode):
            return "a folder above it is a link"
    if not stat.S_ISREG(mode):
        return "not a regular file"
    if digest is None and path not in NO_SHA_OK and path != RECORD:
        return "no content was recorded for it"
    if digest is not None:
        try:
            with open(here, "rb") as f:
                if hashlib.sha256(f.read()).hexdigest() != digest:
                    return "changed since it was installed"
        except OSError:
            return "cannot be read"
    return ""


def to_add(root):
    """The recorded files that may be force-added, and the ones refused."""
    why = _refusal(root, RECORD, None)
    if why is None:
        return [], []
    if why:
        return [], [(RECORD, why)]
    with open(os.path.join(root, RECORD), encoding="utf-8") as f:
        created = json.load(f).get("created") or {}
    paths, skipped = [], []
    for path, digest in sorted(created.items()):
        why = _refusal(root, path, digest)
        if why == "":
            paths.append(path)
        elif why:
            skipped.append((path, why))
    return paths, skipped


def _git(root, *args):
    return subprocess.run(["git", "-C", root, "--literal-pathspecs", *args], capture_output=True, text=True)


def main(argv):
    if argv[1:2] == ["--root"] and len(argv) == 3:
        root = argv[2]
    elif len(argv) == 1:
        # The engine's shared resolver says which project this is.
        sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
        from fx_engine import project_paths
        try:
            root = project_paths.root()
        except Exception as exc:  # no project here, or a broken install record
            print(f"add_installed: {exc}", file=sys.stderr)
            return 1
    else:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        paths, skipped = to_add(root)
    except (OSError, ValueError, AttributeError) as exc:
        print(f"add_installed: cannot read {RECORD}: {exc}", file=sys.stderr)
        return 1
    for start in range(0, len(paths), 500):
        res = _git(root, "add", "-f", "--", *paths[start:start + 500])
        if res.returncode != 0:
            print(f"add_installed: git add failed: {res.stderr.strip()}", file=sys.stderr)
            return 1
    print(f"add_installed: staged {len(paths)} installed files")
    tracked = set(_git(root, "ls-files", "-z").stdout.split("\0"))
    for path, why in skipped:
        if path not in tracked:
            print(f"  not added: {path} ({why})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
