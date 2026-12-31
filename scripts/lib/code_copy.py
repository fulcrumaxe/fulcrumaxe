#!/usr/bin/env python3
"""Keep the plans repository's copy of the code up to date (two-repository mode).

The plans repository holds a file copy of the code repository plus the project's
private files, with no shared history. Agents start their work from that copy, so
it has to follow every merge in the code repository.

    python3 -I code_copy.py [PROJECT]            copy the code and push
    python3 -I code_copy.py [PROJECT] --behind   only say so when the copy is behind
    python3 -I code_copy.py PROJECT --workflows TREE
        put the code repository's workflow files into a tree of the plans
        repository, ignored by git there (preflight does this before the tests)

Without PROJECT it is the project this engine is installed in.

Git plumbing only: the checkout's index and HEAD are not touched, and the one
file of the checkout that can be written is `.gitignore` (below). A symbolic
link is copied as a link. It writes only when the config names a
`code_repo` and says `"code_copy": true`, as the two-repository install does.

The same commit keeps `.autonomous-team/plane-overlay.txt` naming the plans
repository's own files, so that publishing one of them is refused.

The code repository's root `.gitignore` is repeated in a marked block at the
top of the plans repository's one, so that what the code ignores (local data,
keys, build output) cannot be committed there. Every other line stands after
the block and so outranks it. It goes into the copy commit when the plans
repository already has the file and the folder's copy of it is unchanged;
otherwise (a fresh install, or an edit in progress) into the folder's file, to
be committed with it.
"""

import fcntl
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time

TRAILER = "Code-Copy-Of:"
# The plans repository's own files: never copied over, whatever the code holds.
OWN_FILES = (b"CLAUDE.md", b".gitignore")
# Workflows too: a copy of them would run the builds a second time, in private.
OWN_DIRS = (b".autonomous-team/", b".fulcrumaxe/", b".claude/", b".github/workflows/")
NO_OBJECT = "0" * 40
# What code-plane-pr.sh refuses to publish. It goes into the copy commit, so every worktree has it.
OVERLAY = b".autonomous-team/plane-overlay.txt"
ALWAYS_PRIVATE = (b".autonomous-team", b".fulcrumaxe", b".claude", b"CLAUDE.md", b".gitignore")
IGNORE = b".gitignore"
IGNORE_MARK = b"fulcrumaxe: ignored by the code repository"
IGNORE_START = b"# >>> " + IGNORE_MARK + b" (the code copy keeps this block) >>>"
IGNORE_END = b"# <<< " + IGNORE_MARK + b" <<<"
# A rule of the code repository must not hide the plans repository's own places.
IGNORE_KEPT = (b"!/.autonomous-team/", b"!/.claude/", b"!/.fulcrumaxe/", b"!/CLAUDE.md")
FILE_MODES = (b"100644", b"100755")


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


def with_code_rules(text, rules):
    """`text` (a .gitignore) with the code repository's `rules` as its first block."""
    bom = b"\xef\xbb\xbf"
    head = bom if text.startswith(bom) else b""
    lines = text[len(head):].splitlines(keepends=True)
    starts = [i for i, line in enumerate(lines) if line.rstrip(b"\r\n") == IGNORE_START]
    ends = [i for i, line in enumerate(lines) if line.rstrip(b"\r\n") == IGNORE_END]
    if starts or ends:
        if len(starts) != 1 or len(ends) != 1 or ends[0] < starts[0]:
            raise CopyError(
                "nothing was copied. .gitignore holds the code copy's marker lines in a broken form. "
                "Delete the marked lines and run this again."
            )
        del lines[starts[0] : ends[0] + 1]
    wanted = [
        line
        for line in rules.removeprefix(bom).splitlines()
        if IGNORE_MARK not in line and b"AUTONOMOUS_TEAM_BOOTSTRAP_GITIGNORE" not in line
    ]
    block = []
    if any(line.strip() and not line.startswith(b"#") for line in wanted):
        block = [IGNORE_START, *wanted, *IGNORE_KEPT, IGNORE_END]
    return head + b"".join(line + b"\n" for line in block) + b"".join(lines)


def code_rules(root, code):
    entry = tree(root, code).get(IGNORE, b"")
    if not entry.startswith(FILE_MODES):
        return b""
    return git(root, "cat-file", "blob", f"{code}:{IGNORE.decode()}")


def ignore_entry(root, plans, have, rules):
    """The tree line for the plans repository's .gitignore, or None. Writes the
    folder's file instead when the commit would collide with it."""
    entry = have.get(IGNORE)
    unchanged = not git(root, "--no-optional-locks", "status", "--porcelain", "--", ".gitignore").strip()
    if entry and entry.startswith(FILE_MODES) and unchanged:
        text = git(root, "cat-file", "blob", f"{plans}:{IGNORE.decode()}")
        new = with_code_rules(text, rules)
        if new == text:
            return None
        sha = git(root, "hash-object", "-w", "--stdin", data=new).strip()
        return entry.split()[0] + b" " + sha + b"\t" + IGNORE
    write_folder_ignore(root, rules)
    return None


def write_folder_ignore(root, rules):
    path = os.path.join(root, ".gitignore")
    try:
        if os.path.lexists(path) and (os.path.islink(path) or not os.path.isfile(path)):
            print("code copy: .gitignore is not a plain file, so the code repository's ignore rules "
                  "were not added to it", file=sys.stderr)
            return
        text, mode = b"", 0o644
        if os.path.exists(path):
            with open(path, "rb") as handle:
                text, mode = handle.read(), os.fstat(handle.fileno()).st_mode & 0o777
        new = with_code_rules(text, rules)
        if new == text:
            return
        descriptor, temporary = tempfile.mkstemp(dir=root, prefix=".gitignore.")
        try:
            with os.fdopen(descriptor, "wb") as handle:
                handle.write(new)
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        finally:
            if os.path.lexists(temporary):
                os.unlink(temporary)
    except OSError as error:
        raise CopyError(f"cannot write .gitignore: {error}") from error
    print("code copy: added what the code repository ignores to .gitignore; commit it with your files")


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
    # Before anything is pushed, and before the copy's files can reach the folder.
    ignore = ignore_entry(root, plans, have, code_rules(root, code))
    lines += [ignore] if ignore else []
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


WORKFLOWS_DIR = ".github/workflows/"


def plain_name(path):
    """True for a file name directly under .github/workflows/ and nothing else."""
    leaf = path.removeprefix(WORKFLOWS_DIR)
    return (leaf != path and leaf not in ("", ".", "..") and leaf.lower() != ".git"
            and "/" not in leaf and not leaf.endswith(" ")
            and not any(ord(c) < 32 or ord(c) == 127 for c in leaf))


def inside(tree_dir, path):
    """The file `path` names in the tree; refused when a link would take it elsewhere."""
    current = tree_dir
    for part in path.split("/"):
        current = os.path.join(current, part)
        if os.path.islink(current):
            raise CopyError(f"{current} is a link; the workflow files are not written through it. Remove it.")
    return current


def regular(filename):
    """False when nothing is there. Anything but a plain file is refused: reading a pipe never ends."""
    try:
        mode = os.lstat(filename).st_mode
    except FileNotFoundError:
        return False
    if not stat.S_ISREG(mode):
        raise CopyError(f"{filename} is not a plain file; remove it.")
    return True


def blob_of(root, filename):
    """The blob id of a plain file's bytes, None when there is nothing there."""
    if not regular(filename):
        return None
    with open(filename, "rb") as handle:
        return git(root, "hash-object", "--stdin", data=handle.read()).decode().strip()


def write_beside(filename, data):
    """Write a new file next to `filename` and put it in its place."""
    descriptor, temporary = tempfile.mkstemp(dir=os.path.dirname(filename), prefix=".fx-")
    try:
        with os.fdopen(descriptor, "wb") as handle:
            handle.write(data)
        os.chmod(temporary, 0o644)
        os.replace(temporary, filename)
    finally:
        if os.path.lexists(temporary):
            os.unlink(temporary)


def record_file(tree_dir):
    return os.path.join(git(tree_dir, "rev-parse", "--absolute-git-dir").decode().strip(),
                        "fulcrumaxe-workflows.json")


def read_record(filename):
    """{path: blob} of what was put into a tree; anything else in the file is dropped."""
    try:
        if not stat.S_ISREG(os.lstat(filename).st_mode):
            return {}
        with open(filename, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, RecursionError):
        return {}  # every file that differs is then kept, and named
    if not isinstance(data, dict):
        return {}
    return {name: sha for name, sha in data.items() if plain_name(name) and isinstance(sha, str)}


def ignore_in_clone(tree_dir, name):
    """Name one file in the clone's own exclude list and see that git now ignores it."""
    common = git(tree_dir, "rev-parse", "--git-common-dir").decode().strip()
    exclude = os.path.join(tree_dir, common, "info", "exclude")
    line = b"/" + re.sub(rb"([\\*?\[])", rb"\\\1", os.fsencode(name))
    os.makedirs(os.path.dirname(exclude), exist_ok=True)
    text = b""
    if regular(exclude):
        with open(exclude, "rb") as handle:
            text = handle.read()
    if line not in text.splitlines():
        with open(exclude, "ab") as handle:
            handle.write((b"" if text.endswith(b"\n") or not text else b"\n") + line + b"\n")
    try:
        git(tree_dir, "check-ignore", "-q", "--", name)
    except CopyError:
        raise CopyError(
            f"git would not ignore {name} in {tree_dir}, so `git add -A` could put it into the plans "
            "repository. A .gitignore rule there that starts with ! matches it: remove that rule."
        ) from None


def fetch_again(root, remote, branch):
    """fetch(), tried again: another fetch can hold the ref's lock for a moment."""
    for pause in (1, 2, 4):
        try:
            return fetch(root, remote, branch)
        except CopyError:
            time.sleep(pause)
    return fetch(root, remote, branch)


def put_workflows(root, tree_dir, code_branch):
    """Give a tree of the plans repository the code repository's workflow files.

    The project's own tests may read them. The copy leaves them out so they do not
    run a second time; here they are only files in a folder, which git ignores.
    A file the agent changed is kept. What was put there is remembered per tree,
    so that an unchanged file follows the code repository."""
    check_addresses(root)
    code = fetch_again(root, "code-plane", code_branch)
    wanted = {}
    for path, entry in sorted(tree(root, code).items()):
        name = os.fsdecode(path)
        if not name.startswith(WORKFLOWS_DIR):
            continue
        if plain_name(name) and entry.startswith(FILE_MODES):
            wanted[name] = entry.split()[1].decode()
        else:
            print(f"workflow files: {name!r} is left out: not a plain file directly under {WORKFLOWS_DIR}")
    listed = git(tree_dir, "ls-files", "-z", "--", WORKFLOWS_DIR)
    tracked = {os.fsdecode(p) for p in listed.split(b"\0")}  # the plans repository's own: never touched
    records = record_file(tree_dir)
    record = read_record(records)
    written, kept = 0, []
    for name, sha in wanted.items():
        if name in tracked:
            continue
        target = inside(tree_dir, name)
        ignore_in_clone(tree_dir, name)  # first: nothing is written that git would take
        have = blob_of(root, target)
        if have not in (None, sha, record.get(name)):
            kept.append(name)
            continue
        if have != sha:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            write_beside(target, git(root, "cat-file", "blob", sha))
            written += 1
        record[name] = sha
    # Gone from the code repository: take away what is still as it was put there.
    for name in [n for n in record if n not in wanted]:
        target = inside(tree_dir, name)
        if name not in tracked and blob_of(root, target) == record[name]:
            os.remove(target)
        del record[name]
    write_beside(records, json.dumps(record).encode())
    if written:
        print(f"workflow files: put {written} of the code repository's ({code[:12]}) into {tree_dir}; "
              "git ignores them there. To change one, edit it and publish it with "
              f"code-plane-pr.sh like any other file, with --base-ref {code}")
    listed = git(tree_dir, "ls-files", "-o", "--exclude-standard", "-z", "--", WORKFLOWS_DIR)
    new = [os.fsdecode(p) for p in listed.split(b"\0") if p]
    new = [n for n in new if n != WORKFLOWS_DIR + "fulcrumaxe-ci.yml"]  # the install writes that one
    if new:
        print(f"workflow files: {', '.join(map(repr, new))} is not in the code repository and git shows it: "
              "publish it with code-plane-pr.sh and do not `git add` it to the plans repository")
    for name in kept:
        print(f"workflow files: {name!r} differs from the code repository ({code[:12]}) and is tested as "
              f"it is here. git status does not show it: name it when you publish ({name}=<your file>), "
              "or delete it to get the code repository's")
    if kept:
        print(f"workflow files: kept: {','.join(kept)}")  # preflight puts this on its last line


def workflows(root, tree_dir):
    repeat = f"python3 -I {os.path.abspath(__file__)} {root} --workflows {tree_dir}"
    try:
        found = settings(root)
        # A tree of the code repository has no install stamp, and has its own files.
        if found and os.path.isfile(os.path.join(tree_dir, ".autonomous-team", "engine-install.json")):
            common = git(tree_dir, "rev-parse", "--git-common-dir").decode().strip()
            # One at a time in a clone: they share the exclude list and the fetched ref.
            with open(os.path.join(tree_dir, common, "fulcrumaxe-workflows.lock"), "ab") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                put_workflows(root, tree_dir, found[0])
    except (CopyError, OSError) as error:
        check = f"Check that `git -C {root} fetch code-plane` works, then" if str(error).startswith(
            "git fetch") else "Then"
        print("workflow files: the project's tests need the code repository's workflow files, and they "
              f"could not be put into {tree_dir}: {error}\n{check} repeat: {repeat}", file=sys.stderr)
        return 1
    return 0


def unrecorded(tree_dir, name):
    """Print the ignored files under `name` that are not workflow files as they were put there.
    The cleaners ask: anything printed keeps the worktree."""
    try:
        record = read_record(record_file(tree_dir))
        listed = git(tree_dir, "ls-files", "-o", "-i", "--exclude-standard", "-z", "--", name)
        for path in (os.fsdecode(p) for p in listed.split(b"\0") if p):
            if path not in record or blob_of(tree_dir, inside(tree_dir, path)) != record[path]:
                print(path)
    except (CopyError, OSError) as error:
        print(f"code copy: {error}", file=sys.stderr)
        return 1
    return 0


def installed_in():
    """The project this engine is installed in, told by where its files are."""
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    from fx_engine import project_paths  # noqa: PLC0415

    return str(project_paths.install_root())


def main(argv):
    if len(argv) == 4 and argv[2] == "--workflows":
        return workflows(os.path.abspath(argv[1]), os.path.abspath(argv[3]))
    if len(argv) == 4 and argv[1] == "--unrecorded":
        return unrecorded(argv[2], argv[3])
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
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # also under -I
    import no_prompt
    no_prompt.unless_a_person()
    sys.exit(main(sys.argv))
