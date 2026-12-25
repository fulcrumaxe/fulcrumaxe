#!/usr/bin/env python3
"""The merge gate in a two-repository project (plans and code).

The code repository has no engine files, so the install stamp and the test
command come from the plans repository's origin/<default branch>, fetched now:
never from a working tree, and never from the pull request.

    two_repo_gate.py is            "yes" when this install is a two-repository one
    two_repo_gate.py plans         its folder and the fetched plans commit, two lines
    two_repo_gate.py missing ROOT  one line while origin lacks the engine's settings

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
            "`git remote -v` in %s names the repositories in %s, and that `git fetch origin` works."
            % (root, CONFIG)) from None


def commands(root):
    """The one line that puts the engine's settings on the plans repository."""
    r, b = shlex.quote(root), shlex.quote(plans_branch(root))
    # Stops off the default branch (it would publish that branch), and commits
    # these two files only, whatever else is staged.
    files = "%s %s" % (STAMP, CONFIG)
    return ("{ [ \"$(git -C %s branch --show-current)\" = %s ] || { echo \"first switch to the branch %s\" >&2; "
            "false; }; } && git -C %s add %s && { git -C %s diff --cached --quiet -- %s || git -C %s commit "
            "-m 'Add the engine settings' -- %s; } && git -C %s pull --rebase --autostash origin %s && "
            "git -C %s push origin HEAD:%s"
            % (r, b, plans_branch(root), r, files, r, files, r, files, r, b, r, b))


def missing(root):
    """"" or one line: the plans repository, as last fetched or pushed, lacks
    the engine's settings or has other `tests` than this folder."""
    if not two_repo(root):
        return ""
    ref = "refs/remotes/origin/" + plans_branch(root)
    if not all(_git(root, "cat-file", "-t", "%s:%s" % (ref, name)) == "blob" for name in (STAMP, CONFIG)):
        return ("Two repositories: the plans repository does not have the engine's settings yet, so no "
                "pull request can be merged. Run: " + commands(root))
    try:
        pushed = json.loads(_git(root, "show", "%s:%s" % (ref, CONFIG))).get("tests")
    except (ValueError, AttributeError):
        pushed = None
    if _read(root, CONFIG).get("tests") != pushed:
        return ("Two repositories: `tests` in %s is not what the plans repository has, and the merge "
                "gate uses the pushed one. Run: %s" % (CONFIG, commands(root)))
    return ""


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
        raise ValueError(
            "the plans repository's default branch has no %s. In the project folder run: git add %s %s, "
            "commit, and push to the plans repository." % (STAMP, STAMP, CONFIG))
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
        if len(args) == 2 and args[0] == "missing":
            line = missing(args[1])
            if line:
                print(line)
            return 0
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
    sys.exit(main(sys.argv))
