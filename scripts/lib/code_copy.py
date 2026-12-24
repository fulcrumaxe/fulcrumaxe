#!/usr/bin/env python3
"""Keep the plans repository's copy of the code up to date (two-repository mode).

The plans repository holds a file copy of the code repository plus the project's
private files, with no shared history. Agents start their work from that copy, so
it has to follow every merge in the code repository.

    python3 -I code_copy.py [PROJECT]            copy the code and push
    python3 -I code_copy.py [PROJECT] --behind   only say so when the copy is behind

Without PROJECT it is the project this engine is installed in.

Git plumbing only: nothing in the checkout, its index or HEAD is touched. A
symbolic link is copied as a link. It writes only when the config names a
`code_repo` and says `"code_copy": true`, as the two-repository install does.

The same commit keeps `.autonomous-team/plane-overlay.txt` naming the plans
repository's own files, so that publishing one of them is refused.
"""

import json
import os
import re
import subprocess
import sys
import tempfile

TRAILER = "Code-Copy-Of:"
# The plans repository's own files: never copied over, whatever the code holds.
OWN_FILES = (b"CLAUDE.md", b".gitignore")
# Workflows too: a copy of them would run the builds a second time, in private.
OWN_DIRS = (b".autonomous-team/", b".fulcrumaxe/", b".claude/", b".github/workflows/")
NO_OBJECT = "0" * 40
# What code-plane-pr.sh refuses to publish. It goes into the copy commit, so every worktree has it.
OVERLAY = b".autonomous-team/plane-overlay.txt"
ALWAYS_PRIVATE = (b".autonomous-team", b".fulcrumaxe", b".claude", b"CLAUDE.md", b".gitignore")


class CopyError(Exception):
    pass


def git(root, *args, data=None, env=None):
    clean = dict(os.environ)
    for name in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY"):
        clean.pop(name, None)
    clean.update({"GIT_TERMINAL_PROMPT": "0", "GIT_NO_REPLACE_OBJECTS": "1"})
    clean.update(env or {})
    try:
        done = subprocess.run(
            ["git", "-C", root, *args], input=data, env=clean, capture_output=True, timeout=300
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise CopyError(f"git {args[0]} failed: {error}") from error
    if done.returncode != 0:
        raise CopyError(f"git {args[0]} failed: {done.stderr.decode(errors='replace').strip()}")
    return done.stdout


def settings(root):
    """(code branch, plans branch); None when this is not a two-repository project,
    False when it is one that has not switched the copy on."""
    state = os.path.join(root, ".autonomous-team")
    if not os.path.isfile(os.path.join(state, "engine-install.json")):
        return None
    try:
        with open(os.path.join(state, "config.json"), encoding="utf-8") as handle:
            config = json.load(handle)
    except FileNotFoundError:
        return None
    except (OSError, ValueError) as error:
        raise CopyError(f"cannot read .autonomous-team/config.json: {error}") from error
    if not config.get("code_repo") or config.get("code_repo") == config.get("repo"):
        return None
    # A project may fill its second repository its own way: never push there unasked.
    if config.get("code_copy") is not True:
        return False
    try:
        head =git(root, "symbolic-ref", "refs/remotes/origin/HEAD").decode().strip()
        plans = head.removeprefix("refs/remotes/origin/")
    except CopyError:
        plans = "main"
    return config.get("code_default_branch") or "main", plans


def fetch(root, remote, branch):
    ref = f"refs/remotes/{remote}/{branch}"
    git(root, "fetch", "--quiet", "--no-tags", remote, f"+refs/heads/{branch}:{ref}")
    return git(root, "rev-parse", "--verify", f"{ref}^{{commit}}").decode().strip()


def last_copied(root, plans):
    message = git(root, "log", "-1", f"--grep=^{TRAILER} ", "--format=%B", plans).decode(errors="replace")
    found = [line.split()[1] for line in message.splitlines() if line.startswith(TRAILER + " ")]
    return found[-1] if found else None


def tree(root, commit):
    entries = {}
    for record in git(root, "ls-tree", "-r", "-z", "--full-tree", commit).split(b"\0"):
        if record:
            meta, path = record.split(b"\t", 1)
            mode, _kind, sha = meta.split()
            entries[path] = mode + b" " + sha
    return entries


def is_own(path):
    return path in OWN_FILES or path.startswith(OWN_DIRS)


def parents(path):
    parts = path.split(b"/")
    return [b"/".join(parts[:i]) for i in range(1, len(parts))]


def refused(old, new, have):
    """Paths where writing the copy would lose something only the plans repository has."""
    paths = {p for p in set(old) | set(new) if have.get(p) not in (old.get(p), new.get(p))}
    # A file on one side where the other has a folder.
    paths.update(parent for path in new for parent in parents(path) if parent in have and parent not in old)
    paths.update(p for p in have if p not in old and any(parent in new for parent in parents(p)))
    return sorted(paths)


def check_addresses(root):
    """Stop when origin is not the plans repository or code-plane is not the code repository."""
    with open(os.path.join(root, ".autonomous-team", "config.json"), encoding="utf-8") as handle:
        config = json.load(handle)
    for remote, key in (("origin", "repo"), ("code-plane", "code_repo")):
        urls = []
        for name in ("url", "pushurl"):
            try:
                urls += git(root, "config", "--get-all", f"remote.{remote}.{name}").decode().splitlines()
            except CopyError:
                pass  # not set
        want = str(config.get(key) or "").lower()
        for url in urls or [""]:
            parts = re.split(r"[/:]", url.lower().rstrip("/").removesuffix(".git"))
            if "/".join(parts[-2:]) != want:
                # The address itself is not printed: it can carry a token.
                raise CopyError(
                    f'nothing was copied. An address of the git remote {remote} is not the repository '
                    f'that "{key}" names in .autonomous-team/config.json ({want or "not set"}). '
                    f"Check it with `git remote -v`."
                )


def overlay_entry(root, plans, have, plans_only):
    """The tree line for the overlay list with what is missing added, or None."""
    text = git(root, "cat-file", "blob", f"{plans}:{OVERLAY.decode()}") if OVERLAY in have else b""
    listed = {line.strip() for line in text.splitlines()}
    wanted = [b"/" + p for p in ALWAYS_PRIVATE]
    wanted += [
        b"/" + p
        for p in sorted(plans_only)
        if p.split(b"/")[0] not in ALWAYS_PRIVATE and b"\n" not in p and b"\r" not in p
    ]
    missing = [entry for entry in wanted if entry not in listed]
    if not missing:
        return None
    if not text:
        text = b"# Never published to the code repository. The copy adds lines; yours stay.\n"
    text = text.rstrip(b"\n") + b"\n" + b"".join(entry + b"\n" for entry in missing)
    sha = git(root, "hash-object", "-w", "--stdin", data=text).strip()
    return b"100644 " + sha + b"\t" + OVERLAY


def copy_once(root, code_branch, plans_branch):
    check_addresses(root)
    plans = fetch(root, "origin", plans_branch)
    code = fetch(root, "code-plane", code_branch)
    previous = last_copied(root, plans)
    old = {p: v for p, v in tree(root, previous).items() if not is_own(p)} if previous else {}
    new = {p: v for p, v in tree(root, code).items() if not is_own(p)}
    have = tree(root, plans)

    lost = refused(old, new, have)
    if lost:
        names = "\n".join("  " + repr(p.decode(errors="backslashreplace")) for p in lost[:20])
        if len(lost) > 20:
            names += f"\n  and {len(lost) - 20} more"
        raise CopyError(
            f"nothing was copied. These files on {plans_branch} of the plans repository differ from the "
            f"code repository and would be lost:\n{names}\nMove what you want to keep into the code "
            f"repository (or rename it), give these files on {plans_branch} the code repository's content "
            "or remove them, push, and run this again."
        )

    lines = [f"0 {NO_OBJECT}\t".encode() + p for p in sorted(set(old) - set(new)) if p in have]
    lines += [new[p] + b"\t" + p for p in sorted(new) if have.get(p) != new[p]]
    overlay = overlay_entry(root, plans, have, set(have) - set(old) - set(new))
    lines += [overlay] if overlay else []
    if previous == code and not lines:
        print("code copy: the plans repository's copy is up to date")
        return
    gitdir = git(root, "rev-parse", "--absolute-git-dir").decode().strip()
    with tempfile.TemporaryDirectory(dir=gitdir, prefix="code-copy-") as scratch:
        env = {"GIT_INDEX_FILE": os.path.join(scratch, "index")}
        git(root, "read-tree", plans, env=env)
        if lines:
            git(root, "update-index", "-z", "--index-info", data=b"".join(line + b"\0" for line in lines), env=env)
        written = git(root, "write-tree", env=env).decode().strip()
    message = f"Copy the code from code-plane {code[:12]}\n\n{TRAILER} {code}\n"
    commit = git(root, "commit-tree", written, "-p", plans, "-m", message).decode().strip()
    git(root, "push", "--quiet", "origin", f"{commit}:refs/heads/{plans_branch}")
    print(f"code copy: copied code-plane {code[:12]} to {plans_branch} of the plans repository ({len(lines)} files)")
    print(f"code copy: the project folder gets it with `git pull` on {plans_branch}")


def installed_in():
    """The project this engine is installed in, told by where its files are."""
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    from fx_engine import project_paths  # noqa: PLC0415

    return str(project_paths.install_root())


def main(argv):
    behind = "--behind" in argv[1:]
    rest = [a for a in argv[1:] if a != "--behind"]
    if len(rest) > 1 or any(a.startswith("-") for a in rest):
        print("usage: code_copy.py [PROJECT] [--behind]", file=sys.stderr)
        return 2
    root = os.path.abspath(rest[0] if rest else installed_in())
    repeat = f"python3 -I {os.path.abspath(__file__)} {root}"
    try:
        found = settings(root)
        if found is False and not behind:
            print('code copy: off ("code_copy": true in .autonomous-team/config.json switches it on)')
        if not found:
            return 0
        code_branch, plans_branch = found
        if behind:
            code = fetch(root, "code-plane", code_branch)
            if last_copied(root, fetch(root, "origin", plans_branch)) != code:
                print(f"code copy: the plans repository is behind the code repository. Repeat it: {repeat}")
            return 0
        try:
            copy_once(root, code_branch, plans_branch)
        except CopyError as error:
            if not str(error).startswith("git push failed"):
                raise
            # Someone else pushed in between: start over from their commit, once.
            copy_once(root, code_branch, plans_branch)
    except CopyError as error:
        print(f"code copy: {error}\nRepeat it with: {repeat}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
