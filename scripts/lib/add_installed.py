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
import shlex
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


def created_map(value):
    """"created" of the record as {path: sha256 or None}; a list, or the older {path: sha256}."""
    if isinstance(value, dict):
        return dict(value)
    if isinstance(value, list):
        return {r["path"]: r.get("sha256") for r in value if isinstance(r, dict) and isinstance(r.get("path"), str)}
    return {}


def to_add(root):
    """The recorded files that may be force-added, and the ones refused."""
    why = _refusal(root, RECORD, None)
    if why is None:
        return [], []
    if why:
        return [], [(RECORD, why)]
    with open(os.path.join(root, RECORD), encoding="utf-8") as f:
        created = created_map(json.load(f).get("created"))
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


def _json(root, name):
    try:
        with open(os.path.join(root, name), encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _setting(name):
    return "/".join((".autonomous-team", name))  # always joined to a root


def commit_title(root):
    stamp = _json(root, _setting("engine-install.json"))
    commit = str(stamp.get("engine_commit") or "")[:7]
    return "Update the engine to %s%s" % (stamp.get("engine_version") or "the newest version",
                                          " (%s)" % commit if commit else "")


def commit_command(root):
    """The one command that commits (and, with two repositories, pushes) an update."""
    lib = os.path.dirname(os.path.abspath(__file__))
    if _json(root, _setting("config.json")).get("code_repo"):
        return "python3 -I %s push %s" % (shlex.quote(os.path.join(lib, "two_repo_gate.py")), shlex.quote(root))
    return "python3 %s --root %s --commit" % (shlex.quote(os.path.join(lib, "add_installed.py")), shlex.quote(root))


def _sum_now(root, path):
    """The file's sha256 as it is, "" if it is not a readable plain file."""
    here = os.path.join(root, path)
    if os.path.islink(here) or not os.path.isfile(here):
        return ""
    try:
        with open(here, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()
    except OSError:
        return ""


def commit(root):
    """One repository: commit the engine's files of this update and nothing else."""
    paths, _ = to_add(root)
    record = _json(root, RECORD)
    listed = [row.get("path") for row in record.get("files", []) if isinstance(row, dict)]
    tracked = set(_git(root, "ls-files", "-z").stdout.split("\0"))
    merged = ("CLAUDE.md", ".gitignore", "/".join((".claude", "settings.json")),              RECORD, _setting("engine-install.json"))
    # These were edited on purpose, so only the path and file checks apply: each
    # is compared with its own content, never with what the installer recorded.
    changed = [p for p in [*listed, *merged]
               if isinstance(p, str) and p in tracked and _refusal(root, p, _sum_now(root, p)) == ""]
    names = sorted(set(paths) | set(changed))
    for start in range(0, len(names), 500):
        res = _git(root, "add", "-f", "--", *names[start:start + 500])
        if res.returncode != 0:
            print(f"add_installed: git add failed: {res.stderr.strip()}", file=sys.stderr)
            return 1
    staged = sorted(set(_git(root, "diff", "--cached", "--name-only", "-z").stdout.split("\0")) & set(names))
    if not staged:
        print("add_installed: nothing to commit")
        return 0
    res = _git(root, "commit", "-q", "-m", commit_title(root), "--", *staged)
    if res.returncode != 0:
        print(f"add_installed: git commit failed: {(res.stderr or res.stdout).strip()}", file=sys.stderr)
        return 1
    print(f"add_installed: committed {len(staged)} files: {commit_title(root)}")
    # A file goes in whole, edits of the person's included, so each is named.
    engine = ".fulcrumaxe/engine/"
    inside = sum(p.startswith(engine) for p in staged)
    if inside:
        print(f"  {engine} ({inside} files of the engine)")
    for name in staged:
        if not name.startswith(engine):
            print(f"  {name}")
    # A file that is no longer what the installer wrote holds edits from after it.
    wrote = {row.get("path"): row.get("sha256") for row in record.get("files", []) if isinstance(row, dict)}
    wrote.update(created_map(record.get("created")))
    yours = [p for p in staged if wrote.get(p) and wrote[p] != _sum_now(root, p)]
    if yours:
        print("add_installed: your own edits are in these and were committed with them: " + ", ".join(yours))
    whole = [p for p in merged[:3] if p in staged and p not in yours]
    if whole:
        print("add_installed: %s went in whole, with whatever you have in them." % ", ".join(whole))
    return 0


def main(argv):
    mode = ""
    if argv[1:] and argv[-1] in ("--commit", "--commit-command"):
        mode, argv = argv[-1], argv[:-1]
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
    if mode == "--commit-command":
        print(commit_command(root))
        return 0
    try:
        if mode == "--commit":
            return commit(root)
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
