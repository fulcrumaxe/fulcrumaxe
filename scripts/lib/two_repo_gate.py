#!/usr/bin/env python3
"""The merge gate in a two-repository project (plans and code).

The code repository has no engine files, so the install stamp and the test
command come from the plans repository's origin/<default branch>, fetched now:
never from a working tree, and never from the pull request.

    two_repo_gate.py is            "yes" when this install is a two-repository one
    two_repo_gate.py plans         its folder and the fetched plans commit, two lines
    two_repo_gate.py missing ROOT  one line while origin lacks what the install wrote
    two_repo_gate.py push ROOT     commit exactly that and push it (run by a person)

``project_test_command.py ... --plans FOLDER COMMIT`` uses combined() and gate().
"""
import json
import os
import shlex
import subprocess
import sys

LIB = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, LIB)
import project_test_command as ptc  # noqa: E402

STAMP, CONFIG = ptc.STAMP, ptc.CONFIG


def _git(root, *args):
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE")}
    p = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, env=env)
    return p.stdout.strip() if p.returncode == 0 else ""


def install_project():
    """The main checkout of the project this engine is installed in, told by
    where this file is."""
    engine = os.path.dirname(os.path.dirname(LIB))
    sys.path.insert(0, engine)
    try:
        from fx_engine import project_paths  # noqa: PLC0415
    except ImportError:
        if os.path.basename(os.path.dirname(engine)) == ".fulcrumaxe":
            raise ValueError("the engine install is incomplete: fx_engine cannot be imported") from None
        return engine  # a copy of the scripts alone has no other project
    return project_paths.trusted_main_root()


def _read(root, name):
    try:
        with open(os.path.join(root, name), encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {}
    except (OSError, ValueError) as error:
        raise ValueError("%s cannot be read: %s" % (name, error)) from error
    return data if isinstance(data, dict) else {}


def two_repo(root):
    if not os.path.isfile(os.path.join(root, STAMP)):
        return False
    config = _read(root, CONFIG)
    code = config.get("code_repo")
    repo = config.get("repo") or _read(root, ".autonomous-team/project.json").get("repo")
    # `code_copy` is what the two-repository install writes; a project set up
    # with a code_repo by hand keeps the path it had.
    return bool(code) and code != repo and config.get("code_copy") is True


def plans_branch(root):
    head = _git(root, "symbolic-ref", "refs/remotes/origin/HEAD")
    return head.removeprefix("refs/remotes/origin/") or "main"


def fetch_plans(root):
    import code_copy  # noqa: PLC0415

    try:
        code_copy.check_addresses(root)
        return code_copy.fetch(root, "origin", plans_branch(root))
    except (code_copy.CopyError, OSError, ValueError):
        raise ValueError(
            "the plans repository could not be fetched, so its test command is unknown. Check that "
            "`git remote -v` in %s names the repositories in %s and that `git fetch origin` works. If "
            "nothing was pushed there yet:\n  Run: %s" % (root, CONFIG, push_command(root))) from None


# What the install writes that its manifest does not record (merged files and
# settings). The manifest's own list comes on top.
MANIFEST = STAMP.rsplit("/", 1)[0] + "/engine-files.json"  # a name under the given root
ALSO_WRITTEN = ("CLAUDE.md", ".gitignore", ".claude/settings.json", ".github/workflows/fulcrumaxe-ci.yml",
                CONFIG, ".autonomous-team/project.json", STAMP, MANIFEST)


def _run(root, *args, data=None):
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_INDEX_FILE")}
    # check-ignore refuses literal pathspecs; what writes must not glob.
    literal = ["--literal-pathspecs"] if args[0] in ("add", "commit") else []
    return subprocess.run(["git", *literal, "-C", root, *args], input=data,
                          capture_output=True, text=True, env=env)


def engine_files(root):
    """The files the install's manifest records, those still here."""
    rows = _read(root, MANIFEST).get("files")
    names = [r.get("path") for r in rows if isinstance(r, dict)] if isinstance(rows, list) else []
    return [n for n in names if isinstance(n, str) and n and not os.path.isabs(n)
            and ".." not in n.split("/") and "\n" not in n and os.path.isfile(os.path.join(root, n))]


def plain_file(root, name):
    """A regular file inside *root*, reached through no link and outside .git.
    The list naming it is an ordinary editable file, so ask this when adding."""
    parts = name.split("/")
    if os.path.isabs(name) or "\n" in name or "\0" in name or any(
            p in ("", ".", "..") or p.lower() == ".git" for p in parts):
        return False
    path = root
    for part in parts:
        path = os.path.join(path, part)
        if os.path.islink(path):
            return False
    return os.path.isfile(path)


def installed_files(root):
    """(files the install created that may go in whatever a rule says, those it
    created that the person has changed since). The installer's helper decides."""
    import add_installed  # noqa: PLC0415

    paths, skipped = add_installed.to_add(root)
    return paths, [name for name, reason in skipped if reason.startswith("changed")]


def _ignored(root, names):
    """Those of *names* an ignore rule hides and git does not track yet."""
    out = _run(root, "check-ignore", "--stdin", "-z", data="".join(n + "\0" for n in names)).stdout
    return set(filter(None, out.split("\0")))


def to_publish(root):
    """(files to add, those of them to force, those an ignore rule keeps out)."""
    paths, changed = installed_files(root)
    installed = {n for n in paths if plain_file(root, n)}
    # A changed one goes in only if no rule ignores it, and is named otherwise.
    names = sorted({n for n in (*engine_files(root), *ALSO_WRITTEN, *changed) if plain_file(root, n)} | installed)
    ignored = _ignored(root, names)
    forced = ignored & installed
    left_out = ignored - forced
    return [n for n in names if n not in left_out], sorted(forced), sorted(left_out)


def _unpushed_files(root, ref):
    listing = _run(root, "ls-tree", "-r", "-z", "--full-tree", ref).stdout
    pushed = {}
    for record in listing.split("\0"):
        if record:
            meta, path = record.split("\t", 1)
            pushed[path] = meta.split()[2]
    names = to_publish(root)[0]
    absent = [n for n in names if n not in pushed]
    # A changed engine file counts too. The merged files are the person's to edit.
    mine = [n for n in engine_files(root) if n in pushed and n in names and n not in ALSO_WRITTEN
            and not os.path.islink(os.path.join(root, n))]
    if mine:
        hashes = _run(root, "hash-object", "--stdin-paths", data="".join(n + "\n" for n in mine))
        absent += [n for n, h in zip(mine, hashes.stdout.split()) if h != pushed[n]]
    return absent


def push_command(root):
    """The one command that puts what the install wrote on the plans repository."""
    installed = os.path.join(root, ".fulcrumaxe", "engine", "scripts", "lib", "two_repo_gate.py")
    script = installed if os.path.isfile(installed) else os.path.abspath(__file__)
    return "python3 -I %s push %s" % (shlex.quote(script), shlex.quote(root))


COMMIT_SUBJECT = "Add the engine to the plans repository"
INCLUDE_MINE = "--with-my-commits"
MERGED_FILES = ("CLAUDE.md", ".claude/settings.json", ".gitignore", CONFIG)


def other_commits(root, names, since):
    """"<sha> <subject>" for each commit the push would send that touches more
    than the files this command commits anyway. since None: the whole history."""
    if not _git(root, "rev-parse", "--verify", "--quiet", "HEAD"):
        return []
    revs = ["%s..HEAD" % since] if since else ["HEAD"]
    found = []
    for line in _git(root, "log", "--format=%H %P", *revs).splitlines():
        sha, *parents = line.split()
        touched = _run(root, "diff-tree", "--root", "--no-commit-id", "--name-only", "-r", "-z", sha).stdout
        if len(parents) > 1 or not set(filter(None, touched.split("\0"))) <= set(names):
            found.append(_git(root, "log", "-1", "--format=%h %s", sha))
    return found


def show_files(names, changed):
    """What the commit will hold, the engine's own folder as one line."""
    engine = ".fulcrumaxe/engine/"
    files = sorted(set(changed) & set(names))
    print("[two-repo] Committing these files:")
    inside = [n for n in files if n.startswith(engine)]
    if inside:
        print("  %s (%d files of the engine)" % (engine, len(inside)))
    for name in files:
        if not name.startswith(engine):
            print("  " + name)
    whole = [n for n in MERGED_FILES if n in files]
    if whole:
        print("[two-repo] %s go in whole, with whatever you have in them." % ", ".join(whole))


def publish(root, include_mine=False):
    """Commit what the install wrote, and nothing else, and push it to the plans
    repository's default branch. 0 on success."""
    import code_copy  # noqa: PLC0415

    def stop(text):
        print("[two-repo] %s Nothing was pushed." % text, file=sys.stderr)
        return 1

    if not two_repo(root):
        return stop("%s is not a two-repository install." % root)
    try:
        code_copy.check_addresses(root)
    except (code_copy.CopyError, OSError, ValueError) as error:
        return stop(str(error))
    branch = plans_branch(root)
    current = _git(root, "branch", "--show-current")
    if current != branch:
        return stop("This folder is on the branch %s, and only %s is pushed. Run `git -C %s switch %s` "
                    "(for a new repository: `git -C %s branch -M %s`), then this command again."
                    % (current or "(none)", branch, shlex.quote(root), branch, shlex.quote(root), branch))
    names, forced, left_out = to_publish(root)
    paths = "".join(n + "\0" for n in names)
    from_list = ("--pathspec-from-file=-", "--pathspec-file-nul")
    there = _run(root, "ls-remote", "--exit-code", "origin", "refs/heads/" + branch).returncode
    if there not in (0, 2):  # 2: the repository is still empty
        return stop("The plans repository cannot be reached (git ls-remote origin).")
    since = None
    if there == 0:
        ref = "refs/remotes/origin/" + branch
        done = _run(root, "fetch", "--quiet", "origin", "+refs/heads/%s:%s" % (branch, ref))
        if done.returncode:
            return stop("git fetch failed: %s." % done.stderr.strip())
        since = ref
    # A push sends the whole branch: the person's own commits only when they say so.
    theirs = [] if include_mine else other_commits(root, names, since)
    if theirs:
        print("[two-repo] The push would also send these commits of yours:", file=sys.stderr)
        for line in theirs:
            print("  " + line, file=sys.stderr)
        return stop("Push them yourself first (`git -C %s push origin %s`), or include them:\n  Run: %s %s\n"
                    % (shlex.quote(root), branch, push_command(root), INCLUDE_MINE))
    if left_out:
        print("[two-repo] Left out, because your ignore rules hide them: %s." % ", ".join(left_out))
        print("[two-repo] Agents' worktrees will not have these files.")
    # -f names exact files only: those the install created and nobody changed since.
    # A file already tracked needs -f too where its folder is ignored: git refuses
    # the plain add although nothing new gets in.
    tracked = set(_run(root, "ls-files", "-z").stdout.split("\0"))
    known = set(forced) | (tracked & set(names))
    for group, flags in (([n for n in names if n not in known], ()), (sorted(known), ("-f",))):
        if not group:
            continue
        done = _run(root, "add", *flags, *from_list, data="".join(n + "\0" for n in group))
        if done.returncode:
            return stop("git add failed: %s." % done.stderr.strip())
    changed = _run(root, "diff", "--cached", "--name-only", "-z").stdout.split("\0")
    if set(changed) & set(names):
        show_files(names, changed)
        sys.stdout.flush()
        subject = COMMIT_SUBJECT
        if since and _run(root, "cat-file", "-e", "%s:%s" % (since, STAMP)).returncode == 0:
            import add_installed  # noqa: PLC0415

            subject = add_installed.commit_title(root)  # the engine is there already
        done = _run(root, "commit", "-m", subject, *from_list, data=paths)
        if done.returncode:
            return stop("git commit failed: %s." % (done.stderr.strip() or done.stdout.strip()))
    if there == 0:
        done = _run(root, "pull", "--rebase", "--autostash", "origin", branch)
        if done.returncode:
            aborted = _run(root, "rebase", "--abort").returncode == 0
            return stop("git pull failed: %s%s." % (
                done.stderr.strip(),
                ". The rebase was aborted, so your folder is as before the pull; the commit is kept"
                if aborted else ""))
    print("[two-repo] Pushing %d engine files and the settings to branch %s of %s."
          % (len(set(engine_files(root)) & set(names)), branch, _read(root, CONFIG).get("repo") or "origin"),
          flush=True)
    done = _run(root, "push", "origin", "HEAD:refs/heads/" + branch)
    if done.returncode:
        return stop("git push failed: %s." % done.stderr.strip())
    _run(root, "fetch", "--quiet", "origin", "+refs/heads/%s:refs/remotes/origin/%s" % (branch, branch))
    print("[two-repo] %s of the plans repository has the engine and its settings." % branch)
    # The first copy of the code cannot run while the repository is empty.
    return subprocess.run([sys.executable, "-I", os.path.join(LIB, "code_copy.py"), root]).returncode


def missing(root):
    """"" or one line: the plans repository, as last fetched or pushed, lacks
    what the install wrote, or has other `tests` than this folder."""
    if not two_repo(root):
        return ""
    ref = "refs/remotes/origin/" + plans_branch(root)
    run = "\n  Run: " + push_command(root)  # its own line, so it can be copied
    if not _git(root, "rev-parse", "--verify", ref):
        return ("Two repositories: nothing from this folder is on the plans repository yet, so no pull "
                "request can be merged." + run)
    files = _unpushed_files(root, ref)
    if files:
        return ("Two repositories: %d engine or settings file(s), such as %s, are not on the plans "
                "repository; the gate and agents' worktrees read them from there.%s" % (len(files), files[0], run))
    try:
        pushed = json.loads(_git(root, "show", "%s:%s" % (ref, CONFIG))).get("tests")
    except (ValueError, AttributeError):
        pushed = None
    if _read(root, CONFIG).get("tests") != pushed:
        return ("Two repositories: `tests` in %s is not what the plans repository has, and the merge "
                "gate uses the pushed one.%s" % (CONFIG, run))
    return ""


def empty(root):
    """missing()'s line while the plans repository has no default branch at all."""
    if not two_repo(root):
        return ""
    there = _run(root, "ls-remote", "--exit-code", "origin", "refs/heads/" + plans_branch(root))
    return missing(root) if there.returncode == 2 else ""


def _tests(src):
    cfg = src.json(CONFIG)
    return cfg.get("tests") if cfg else None


class Combined(ptc.GitSource):
    """The code tree with the install stamp and tests of the plans repository."""

    def __init__(self, code, stamp, tests):
        self.root, self.sha = code.root, code.sha
        self.code = code
        self.own = {STAMP: stamp}
        if tests is not None:
            self.own[CONFIG] = json.dumps({"tests": tests})
        self.files = code.files | set(self.own)

    def text(self, name):
        return self.own[name] if name in self.own else self.code.text(name)


def combined(code, plans):
    """What the gate reads as the base. The plans repository's `tests` decides;
    the code repository may repeat it but not differ."""
    if not plans.has(STAMP):
        if code.has(STAMP):
            return code  # set up on the code repository itself: as before
        raise ValueError("the plans repository's default branch has no %s.\n  Run: %s"
                         % (STAMP, push_command(plans.root)))
    if plans.has(CONFIG) and plans.json(CONFIG) is None:
        raise ValueError("%s on the plans repository is not a JSON object" % CONFIG)
    mine, theirs = _tests(plans), _tests(code)
    if mine is not None and theirs is not None and mine != theirs:
        raise ValueError(
            "the code repository and the plans repository give different `tests` in %s. The plans "
            "repository's decides: remove the key from the code repository, or make them equal." % CONFIG)
    return Combined(code, plans.text(STAMP), mine)


def gate(code_base, code_head, plans):
    base = combined(code_base, plans)
    if base is code_base:
        return ptc.gate(code_base, code_head)
    # The pull request can only change the code repository's own files.
    if code_base.text(STAMP) != code_head.text(STAMP):
        return "changed:the install stamp"
    if _tests(code_base) != _tests(code_head):
        return "changed:tests in " + CONFIG
    return ptc.gate(base, Combined(code_head, plans.text(STAMP), _tests(plans)))


def main(argv):
    args = argv[1:]
    try:
        if len(args) == 2 and args[0] in ("missing", "empty"):
            line = (missing if args[0] == "missing" else empty)(args[1])
            if line:
                print(line)
            return 0
        if args[:1] == ["push"] and len(args) >= 2 and args[2:] in ([], [INCLUDE_MINE]):
            return publish(os.path.abspath(args[1]), include_mine=bool(args[2:]))
        if args in (["is"], ["plans"]):
            root = install_project()
            if not two_repo(root):
                return 0
            if args == ["is"]:
                print("yes")
            else:
                print(root)
                print(fetch_plans(root))
            return 0
    except ValueError as error:
        print("[two-repo] %s" % error, file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    import no_prompt
    no_prompt.unless_a_person()
    sys.exit(main(sys.argv))
