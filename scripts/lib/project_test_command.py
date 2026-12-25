#!/usr/bin/env python3
"""Pick the test command an installed customer project declares for itself.

Used by scripts/run-pr-tests.sh when the tree is a customer repo, where the
engine's own routing (fx_engine/**, tests/**/*.py, ...) matches nothing.

    project_test_command.py ROOT --base BASE_SHA [--head HEAD_SHA] FIELD

Everything is read from git objects at BASE_SHA (the PR's merge base), never
from the PR head, so a PR cannot pick the command that gates it. HEAD_SHA
(default HEAD) is read only to see whether the PR changes the gate.

Detection order, first match wins:
  1. config   .autonomous-team/config.json  tests.command  (argv list)
              optional tests.install (argv list) runs first
  2. node     package.json scripts.test that is not npm's placeholder;
              pnpm/yarn/npm by lockfile, install first when a lockfile exists
              (or when the project lists dependencies but has no lockfile)
  3. python   pytest config (pyproject [tool.pytest*], pytest.ini,
              setup.cfg [tool:pytest]) or tests/ holding test_*.py
  4. cargo / go   Cargo.toml -> cargo test; go.mod -> go test ./...
  5. none     nothing declared

``project_test_command.py ROOT check`` reads the files on disk instead and says
what is missing or malformed (used by coldstart and start-the-day);
``ROOT run`` runs those commands (preflight in an installed project).

FIELD: gate | arm | install | test | owned | keep-env | json.
  gate   "off" (no install stamp at BASE: not a customer repo),
         "changed:<what>" (the head changes the stamp or the detected
         command), or "ok".
  owned  NUL-separated engine-owned paths from the base's
         .autonomous-team/engine-files.json (they keep engine routing).
Exit 0 on a decision; exit 2 when an explicit tests.command / tests.install
at BASE is malformed. argv fields print NUL-separated.
"""
import json
import os
import re
import subprocess
import sys

STAMP = ".autonomous-team/engine-install.json"
OWNERSHIP = ".autonomous-team/engine-files.json"
# Tool config that changes how the command runs (an .npmrc script-shell, a
# pytest.ini, a conftest.py): any head change to these is a gate change.
TOOL_CONFIG = (".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmfile.cjs",
               "pnpm-workspace.yaml", "pytest.ini", "pyproject.toml",
               "setup.cfg", "conftest.py")


class GitSource:
    def __init__(self, root, sha):
        self.root, self.sha = root, sha
        out = self._git("ls-tree", "-r", "--name-only", "-z", sha)
        self.files = set((out or b"").decode("utf-8", "replace").split("\0")) - {""}

    def _git(self, *args):
        p = subprocess.run(["git", "-C", self.root, *args], capture_output=True)
        return p.stdout if p.returncode == 0 else None

    def has(self, name):
        return name in self.files

    def text(self, name):
        if name not in self.files:
            return ""
        out = self._git("show", "%s:%s" % (self.sha, name))
        return (out or b"").decode("utf-8", "replace")

    def json(self, name):
        try:
            d = json.loads(self.text(name))
        except ValueError:
            return None
        return d if isinstance(d, dict) else None

    def has_test_py(self):
        return any(f.startswith("tests/") and f.rsplit("/", 1)[-1].startswith("test_")
                   and f.endswith(".py") for f in self.files)


CONFIG = ".autonomous-team/config.json"
# One key to add, not a whole file to paste over the other settings.
EXAMPLE = '"tests": {"command": ["npm", "test"]}'
NO_TESTS = ("This project declares no tests, so the merge gate will let nothing through. "
            "Add this key to %s, keep the others, commit and push it: %s" % (CONFIG, EXAMPLE))
# Two repositories: the code, and its test script, may not be in this folder yet.
NOT_HERE_YET = ("Two repositories: no test command is in this folder yet. A test script in the code "
                "repository is used once the code is here (git pull); start of day checks again. If "
                "the code has none, add this key to %s, keep the others, commit and push it: %s"
                % (CONFIG, EXAMPLE))
NOT_COMMITTED = ("The test command is not committed yet. The merge gate reads the committed "
                 "one: commit %s." % CONFIG)


def _argv(value, key):
    if (not isinstance(value, list) or not value
            or not all(isinstance(x, str) and x for x in value)):
        raise ValueError(
            "tests.%s in %s must be a non-empty list of non-empty strings (an argv "
            "list, not a shell string), for example: %s" % (key, CONFIG, EXAMPLE))
    return value


class WorkTreeSource(GitSource):
    """The files as they are on disk, for checking what a person just typed."""

    def __init__(self, root):
        self.root, self.sha = root, None
        out = self._git("ls-files", "-z", "--cached", "--others", "--exclude-standard")
        self.files = set((out or b"").decode("utf-8", "replace").split("\0")) - {""}
        if os.path.isfile(os.path.join(root, CONFIG)):
            self.files.add(CONFIG)

    def text(self, name):
        try:
            with open(os.path.join(self.root, name), encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return ""


def detect(src):
    cfg = src.json(CONFIG)
    if cfg is None and src.has(CONFIG):
        raise ValueError("%s is not a JSON object; nothing in it can be read" % CONFIG)
    tests = cfg.get("tests") if cfg else None
    if tests is not None and not isinstance(tests, dict):
        raise ValueError("tests in %s must be an object, for example: %s" % (CONFIG, EXAMPLE))
    if tests and "command" in tests:
        out = {"arm": "config", "test": _argv(tests["command"], "command"),
               "install": None}
        if "install" in tests:
            out["install"] = _argv(tests["install"], "install")
        return out

    pkg = src.json("package.json")
    if pkg:
        scripts = pkg.get("scripts")
        script = scripts.get("test") if isinstance(scripts, dict) else None
        if (isinstance(script, str) and script.strip()
                and "no test specified" not in script):
            if src.has("pnpm-lock.yaml"):
                tool, install = "pnpm", ["pnpm", "install", "--frozen-lockfile"]
            elif src.has("yarn.lock"):
                tool, install = "yarn", ["yarn", "install", "--frozen-lockfile"]
            elif src.has("package-lock.json") or src.has("npm-shrinkwrap.json"):
                tool, install = "npm", ["npm", "ci"]
            else:
                tool = "npm"
                has_deps = any(isinstance(pkg.get(k), dict) and pkg.get(k)
                               for k in ("dependencies", "devDependencies"))
                install = ["npm", "install"] if has_deps else None
            return {"arm": "node", "test": [tool, "test"], "install": install,
                    "script": script}

    pytest_cfg = (
        src.has("pytest.ini")
        or "[tool.pytest" in src.text("pyproject.toml")
        or "[tool:pytest]" in src.text("setup.cfg")
        or src.has_test_py()
    )
    if pytest_cfg:
        return {"arm": "python", "test": ["python3", "-m", "pytest", "-q"],
                "install": None}

    if src.has("Cargo.toml"):
        return {"arm": "cargo", "test": ["cargo", "test"], "install": None}
    if src.has("go.mod"):
        return {"arm": "go", "test": ["go", "test", "./..."], "install": None}
    return {"arm": "none", "test": None, "install": None}


def gate(base, head):
    """off / changed:<what> / ok. Fail closed: any doubt about the head is a change."""
    if not base.has(STAMP):
        return "off"
    base_d = detect(base)  # malformed base config raises -> caller exits
    if base.text(STAMP) != head.text(STAMP) or not head.has(STAMP):
        return "changed:the install stamp"
    for name in TOOL_CONFIG:
        if base.text(name) != head.text(name) or base.has(name) != head.has(name):
            return "changed:" + name
    try:
        head_d = detect(head)
    except ValueError:
        return "changed:tests.command/tests.install"
    if head_d != base_d:
        return "changed:the project's test command"
    # A new name here hands that key to every later pull request's tests.
    try:
        if keep_env(head) != keep_env(base):
            return "changed:tests.keep_env"
    except ValueError:
        keep_env(base)  # a malformed base list raises -> caller exits
        return "changed:tests.keep_env"
    return "ok"


def owned(base):
    d = base.json(OWNERSHIP)
    files = d.get("files") if d else None
    if not isinstance(files, list):
        return []
    return [e["path"] for e in files if isinstance(e, dict) and isinstance(e.get("path"), str)]


def keep_env(base):
    """tests.keep_env at BASE: variables the test command keeps although their
    names look like keys or tokens."""
    cfg = base.json(CONFIG)
    tests = cfg.get("tests") if cfg else None
    names = tests.get("keep_env", []) if isinstance(tests, dict) else []
    if (not isinstance(names, list)
            or not all(isinstance(n, str) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", n) for n in names)):
        raise ValueError("tests.keep_env in %s must be a list of variable names" % CONFIG)
    return names


def config_problem(root):
    """Why config.json cannot be read, or "" (also when there is none)."""
    try:
        with open(os.path.join(root, CONFIG), "rb") as f:
            raw = f.read()
    except FileNotFoundError:
        return ""
    except OSError as e:
        return "%s cannot be read: %s" % (CONFIG, e.strerror)
    if raw.startswith(b"\xef\xbb\xbf"):
        return "%s starts with a byte order mark; save it as UTF-8 without one" % CONFIG
    try:
        data = json.loads(raw.decode("utf-8"))
    except UnicodeDecodeError:
        return "%s is not UTF-8 text" % CONFIG
    except ValueError as e:
        return "%s is not valid JSON: %s" % (CONFIG, e)
    return "" if isinstance(data, dict) else "%s is not a JSON object" % CONFIG


def likely_command(src):
    """A test script that is there under a name detect() does not take, or None."""
    for name in ("test.sh", "run-tests.sh", "run_tests.sh", "scripts/test.sh", "scripts/test-all.sh",
                 "scripts/run-tests.sh", "tests/run.sh", "tests/test.sh", "tests/run-tests.sh"):
        if src.has(name):
            return ["bash", name]
    pkg = src.json("package.json")
    scripts = pkg.get("scripts") if pkg else None
    for name in sorted(scripts) if isinstance(scripts, dict) else []:
        if "test" in name and name != "test":
            return ["npm", "run", name]
    if re.search(r"(?m)^test:", src.text("Makefile")):
        return ["make", "test"]
    return None


def check(root):
    """Say what is wrong with the project's test command, if anything.

    Exit 2 for a form the gate cannot read, 0 otherwise; no tests at all, or a
    command not committed yet, is said but is not an error.
    """
    problem = config_problem(root)
    if problem:
        print("[tests] %s" % problem, file=sys.stderr)
        return 2
    try:
        d = detect(WorkTreeSource(root))
    except ValueError as e:
        print("[tests] %s" % e, file=sys.stderr)
        return 2
    if d["arm"] == "none":
        found = likely_command(WorkTreeSource(root))
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        text = NO_TESTS
        try:
            import two_repo_gate  # noqa: PLC0415

            if two_repo_gate.two_repo(root):
                text = NOT_HERE_YET
        except (ImportError, ValueError):
            pass  # a copy of this file alone, or a config said above
        print("[tests] %s" % (text.replace(EXAMPLE, '"tests": {"command": %s}' % json.dumps(found))
                              if found else text))
        try:
            import two_repo_gate  # noqa: PLC0415

            if two_repo_gate.two_repo(root):
                print("[tests] Two repositories: this is checked again at each start of day, once the code "
                      "is in this folder (git pull). The gate reads the pushed setting, so also push it.\n  Run: %s"
                      % two_repo_gate.push_command(root))
        except (ImportError, ValueError):
            pass  # a copy of this file alone, or a config said above
        return 0
    try:
        committed = detect(GitSource(root, "HEAD")).get("test")
    except ValueError:
        committed = None
    if committed != d["test"]:
        print("[tests] %s" % NOT_COMMITTED)
    return 0


def test_command_state(root):
    """"none" for an installed project with no test command, neither set nor
    detected: the loop does not merge there. "yes" when there is one (unsure
    counts as yes), "no" for a tree the engine was not installed into."""
    if config_problem(root):
        return "yes"
    state = "no"
    # What is on disk and what is committed: neither alone can switch it off.
    for src in (WorkTreeSource(root), GitSource(root, "HEAD")):
        cfg = src.json(CONFIG)
        tests = cfg.get("tests") if cfg else None
        if tests is not None and (not isinstance(tests, dict) or "command" in tests):
            return "yes"
        try:
            if src.has(STAMP):
                if detect(src)["arm"] != "none":
                    return "yes"
                state = "none"
        except ValueError:
            return "yes"
    return state


def run(root):
    """Run the project's install and test commands on the files as they are."""
    try:
        d = detect(WorkTreeSource(root))
    except ValueError as e:
        print("[tests] %s" % e, file=sys.stderr)
        return 2
    if d["arm"] == "none":
        print("[WARN] %s" % NO_TESTS)
        return 0
    for argv in (d["install"], d["test"]):
        if not argv:
            continue
        print("[tests] %s" % " ".join(argv), flush=True)
        try:
            rc = subprocess.call(argv, cwd=root)
        except OSError as e:
            print("[tests] cannot run %s: %s" % (argv[0], e.strerror), file=sys.stderr)
            return 1
        if rc:
            return 1
    return 0


def main(argv):
    args = argv[1:]
    if len(args) == 2 and args[1] == "state":
        print(test_command_state(args[0]))
        return 0
    if len(args) == 2 and args[1] == "run":
        return run(args[0])
    if len(args) == 2 and args[1] == "check":
        return check(args[0])
    if len(args) == 2 and args[1] == "config":
        problem = config_problem(args[0])
        if problem:
            print("ERROR: %s" % problem, file=sys.stderr)
        return 2 if problem else 0
    plans_at = None
    if "--plans" in args:  # two repositories: see two_repo_gate.py
        i = args.index("--plans")
        plans_at, args = args[i + 1:i + 3], args[:i] + args[i + 3:]
    try:
        root = args[0]
        base_sha = args[args.index("--base") + 1]
        head_sha = args[args.index("--head") + 1] if "--head" in args else "HEAD"
        field = args[-1] if args[-1] not in (base_sha, head_sha) else "json"
    except (IndexError, ValueError):
        print(__doc__, file=sys.stderr)
        return 2
    base, head = GitSource(root, base_sha), GitSource(root, head_sha)
    try:
        if plans_at is not None:
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            import two_repo_gate  # noqa: PLC0415

            plans = GitSource(*plans_at)
            if field == "gate":
                sys.stdout.write(two_repo_gate.gate(base, head, plans))
                return 0
            base = two_repo_gate.combined(base, plans)
        if field == "gate":
            sys.stdout.write(gate(base, head))
            return 0
        if field == "owned":
            for p in owned(base):
                sys.stdout.write(p + "\0")
            return 0
        if field == "stamped":
            # "no" only for a base that can be read and has no stamp.
            known = base.files and not base.has(".autonomous-team/engine-install.json")
            sys.stdout.write("no" if known else "yes")
            return 0
        if field == "keep-env":
            sys.stdout.write(" ".join(keep_env(base)))
            return 0
        d = detect(base)
    except ValueError as e:
        print("[project-tests] %s" % e, file=sys.stderr)
        return 2
    if field == "arm":
        sys.stdout.write(d["arm"])
    elif field in ("install", "test"):
        for a in d[field] or []:
            sys.stdout.write(a + "\0")
    else:
        print(json.dumps(d))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
