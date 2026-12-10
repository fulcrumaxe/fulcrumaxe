#!/usr/bin/env python3
"""Write a GitHub Actions pipeline for a customer repo that has no CI.

    customer-ci-workflow.py ROOT [--write] [--timeout-minutes N]
                            [--default-branch BRANCH]

Prints the workflow to stdout, or with --write creates
ROOT/.github/workflows/fulcrumaxe-ci.yml. Only the working tree is read.

The test command is NOT decided here. It comes from
scripts/lib/project_test_command.py `detect()`, the same function Gate 1 uses,
so the pipeline and the gate run one command. This file only turns that
answer into steps (toolchain setup, cache, install, test).

One job, one stable check name: "fulcrumaxe-ci / test" (the job's `name:`; a
check-run is named after it). scripts/lib/ci-status-check.sh requires that
name once the base branch carries this file.

Exit codes:
  0  workflow printed / written
  3  no test command could be detected: nothing is generated (a workflow that
     ran nothing would pass trivially). The reason is on stderr.
  4  ROOT already has something under .github/workflows/: left untouched
  2  bad arguments, or an explicit tests.command that is malformed

The engine writes this file once and never edits it afterwards.
"""
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
WORKFLOW_PATH = ".github/workflows/fulcrumaxe-ci.yml"
CHECK_NAME = "fulcrumaxe-ci / test"
DEFAULT_TIMEOUT = 10

# Pinned to full commit SHAs (tag in the trailing comment).
CHECKOUT = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1"
SETUP_NODE = "actions/setup-node@8fccf151e3ba8038c300f83b40c8fd1e94f9c5ce # v7.2.0"
SETUP_PYTHON = "actions/setup-python@6d4fd22b20465ccc0f7354476588e8df7c9ca0e0 # v7.1.0"
SETUP_GO = "actions/setup-go@d8cbb8045d7f43706b9177cceb36c1f91a6644d5 # v7.1.0"

SAFE_REF = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]*$")
SAFE_VERSION = re.compile(r"^[A-Za-z0-9.*^~<>=| -]{1,40}$")


def _load_detector():
    spec = importlib.util.spec_from_file_location(
        "project_test_command", os.path.join(HERE, "project_test_command.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TreeSource:
    """The GitSource interface over a working tree, so detect() is reused as is."""

    def __init__(self, root):
        self.root = root
        files = set()
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x not in (".git", "node_modules")]
            for n in names:
                files.add(os.path.relpath(os.path.join(d, n), root).replace(os.sep, "/"))
        self.files = files

    def has(self, name):
        return name in self.files

    def text(self, name):
        if name not in self.files:
            return ""
        try:
            with open(os.path.join(self.root, name), encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return ""

    def json(self, name):
        try:
            d = json.loads(self.text(name))
        except ValueError:
            return None
        return d if isinstance(d, dict) else None

    def has_test_py(self):
        return any(f.startswith("tests/") and f.rsplit("/", 1)[-1].startswith("test_")
                   and f.endswith(".py") for f in self.files)


def workflows_present(root):
    d = os.path.join(root, ".github", "workflows")
    return os.path.isdir(d) and bool(os.listdir(d))


def default_branch(root):
    for args in (["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                 ["symbolic-ref", "--short", "HEAD"]):
        p = subprocess.run(["git", "-C", root] + args, capture_output=True, text=True)
        b = p.stdout.strip()
        if p.returncode == 0 and b:
            b = b[len("origin/"):] if b.startswith("origin/") else b
            if SAFE_REF.match(b):
                return b
    return "main"


def _cmd(argv):
    for a in argv:
        if re.search(r"[\x00-\x1f\x7f]|\$\{\{", a):
            raise ValueError("a test/install argument has a control character or ${{ }}: %r" % a)
    return shlex.join(argv)


def _node_setup(src, install):
    tool = (install or [None])[0]
    if tool is None:
        tool = "npm"
    lock = {"pnpm": "pnpm-lock.yaml", "yarn": "yarn.lock"}.get(tool)
    if tool == "npm":
        lock = next((n for n in ("package-lock.json", "npm-shrinkwrap.json") if src.has(n)), None)
    with_ = []
    if src.has(".nvmrc"):
        with_.append("node-version-file: .nvmrc")
    else:
        pkg = src.json("package.json") or {}
        eng = pkg.get("engines")
        want = eng.get("node") if isinstance(eng, dict) else None
        if isinstance(want, str) and SAFE_VERSION.match(want.strip()):
            with_.append("node-version: '%s'" % want.strip().replace("'", ""))
        else:
            with_.append("node-version: 'lts/*'")
    if lock and src.has(lock):
        with_.append("cache: %s" % tool)
    steps = []
    if tool == "pnpm":
        # setup-node's pnpm cache needs pnpm on PATH first.
        steps.append(("Enable pnpm", None, "corepack enable"))
    steps.append(("Set up Node", SETUP_NODE, with_))
    return steps


def _python_setup(src):
    with_ = []
    if src.has(".python-version"):
        with_.append("python-version-file: .python-version")
    else:
        with_.append("python-version: '3.x'")
    if src.has("requirements.txt"):
        with_.append("cache: pip")
    steps = [("Set up Python", SETUP_PYTHON, with_)]
    cmd = "python3 -m pip install pytest"
    if src.has("requirements.txt"):
        cmd += "\npython3 -m pip install -r requirements.txt"
    steps.append(("Install dependencies", None, cmd))
    return steps


def build(src, timeout, branch):
    """Returns (yaml_text, None) or (None, reason)."""
    det = _load_detector().detect(src)
    arm = det["arm"]
    if arm == "none" or not det.get("test"):
        return None, ("no test command detected (no tests.command in .autonomous-team/config.json, "
                      "no package.json test script, no pytest config or tests/test_*.py, "
                      "no Cargo.toml or go.mod); a pipeline that ran nothing would pass "
                      "trivially, so none was generated")
    steps = []
    if arm == "node":
        steps += _node_setup(src, det["install"])
    elif arm == "python":
        steps += _python_setup(src)
    elif arm == "go":
        steps.append(("Set up Go", SETUP_GO, ["go-version-file: go.mod"]))
    # cargo and config projects use the toolchain already on ubuntu-latest.
    if det.get("install") and arm != "python":
        steps.append(("Install dependencies", None, _cmd(det["install"])))
    steps.append(("Test", None, _cmd(det["test"])))

    out = []
    w = out.append
    w("# Written once by the fulcrumaxe engine because this repo had no CI.")
    w("# The engine never edits it again: change anything here freely.")
    w("# Runs the same command the merge gate runs (see docs/customer-ci-pipeline.md).")
    w("name: fulcrumaxe-ci")
    w("")
    w("on:")
    w("  pull_request:")
    w("    branches: [%s]" % branch)
    w("")
    w("permissions:")
    w("  contents: read")
    w("")
    w("concurrency:")
    w("  group: fulcrumaxe-ci-${{ github.event.pull_request.number }}")
    w("  cancel-in-progress: true")
    w("")
    w("jobs:")
    w("  test:")
    w("    name: %s" % CHECK_NAME)
    w("    runs-on: ubuntu-latest")
    w("    timeout-minutes: %d" % timeout)
    w("    steps:")
    w("      - uses: %s" % CHECKOUT)
    w("        with:")
    w("          persist-credentials: false")
    for name, action, body in steps:
        w("      - name: %s" % name)
        if action:
            w("        uses: %s" % action)
            w("        with:")
            for line in body:
                w("          %s" % line)
        else:
            w("        run: |")
            for line in body.split("\n"):
                w("          %s" % line)
    return "\n".join(out) + "\n", None


def main(argv):
    args = argv[1:]
    if not args or args[0].startswith("-"):
        print(__doc__, file=sys.stderr)
        return 2
    root, rest = args[0], args[1:]
    write, timeout, branch = False, DEFAULT_TIMEOUT, None
    try:
        i = 0
        while i < len(rest):
            a = rest[i]
            if a == "--write":
                write = True
            elif a == "--timeout-minutes":
                i += 1
                timeout = int(rest[i])
            elif a == "--default-branch":
                i += 1
                branch = rest[i]
            else:
                raise ValueError(a)
            i += 1
        if not 1 <= timeout <= 360:
            raise ValueError("timeout")
        if branch is not None and not SAFE_REF.match(branch):
            raise ValueError("branch")
    except (ValueError, IndexError):
        print(__doc__, file=sys.stderr)
        return 2
    if workflows_present(root):
        print("[customer-ci] %s/.github/workflows/ already has files; left untouched" % root,
              file=sys.stderr)
        return 4
    try:
        text, why = build(TreeSource(root), timeout, branch or default_branch(root))
    except ValueError as e:
        print("[customer-ci] %s" % e, file=sys.stderr)
        return 2
    if text is None:
        print("[customer-ci] %s" % why, file=sys.stderr)
        return 3
    if not write:
        sys.stdout.write(text)
        return 0
    dst = os.path.join(root, WORKFLOW_PATH)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(dst, "x", encoding="utf-8") as f:  # never overwrites
        f.write(text)
    print("[customer-ci] wrote %s" % WORKFLOW_PATH, file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
