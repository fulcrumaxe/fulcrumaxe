#!/usr/bin/env python3
"""Pick the test command an installed customer project declares for itself.

Used by scripts/run-pr-tests.sh when the tree is a customer repo (it carries
.autonomous-team/engine-install.json), where the engine's own routing
(fx_engine/**, tests/**/*.py, ...) matches nothing.

    project_test_command.py ROOT [arm|install|test|display|json]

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

Exit 0 on a decision (including "none"); exit 2 when an explicit
tests.command / tests.install is malformed (an explicit setting is never
silently ignored). argv fields print NUL-separated.
"""
import json
import os
import sys


def _argv(value, key):
    if (not isinstance(value, list) or not value
            or not all(isinstance(x, str) and x for x in value)):
        raise ValueError(
            "tests.%s in .autonomous-team/config.json must be a non-empty "
            "list of non-empty strings (an argv list, not a shell string)" % key)
    return value


def _read_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def _has(root, name):
    return os.path.isfile(os.path.join(root, name))


def _text(root, name):
    try:
        with open(os.path.join(root, name), encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError:
        return ""


def detect(root):
    cfg = _read_json(os.path.join(root, ".autonomous-team", "config.json"))
    tests = cfg.get("tests") if cfg else None
    if isinstance(tests, dict) and "command" in tests:
        out = {"arm": "config", "test": _argv(tests["command"], "command"),
               "install": None}
        if "install" in tests:
            out["install"] = _argv(tests["install"], "install")
        return out

    pkg = _read_json(os.path.join(root, "package.json"))
    if pkg:
        scripts = pkg.get("scripts")
        script = scripts.get("test") if isinstance(scripts, dict) else None
        if (isinstance(script, str) and script.strip()
                and "no test specified" not in script):
            if _has(root, "pnpm-lock.yaml"):
                tool, install = "pnpm", ["pnpm", "install", "--frozen-lockfile"]
            elif _has(root, "yarn.lock"):
                tool, install = "yarn", ["yarn", "install", "--frozen-lockfile"]
            elif _has(root, "package-lock.json") or _has(root, "npm-shrinkwrap.json"):
                tool, install = "npm", ["npm", "ci"]
            else:
                tool = "npm"
                has_deps = any(isinstance(pkg.get(k), dict) and pkg.get(k)
                               for k in ("dependencies", "devDependencies"))
                install = ["npm", "install"] if has_deps else None
            return {"arm": "node", "test": [tool, "test"], "install": install}

    pytest_cfg = (
        _has(root, "pytest.ini")
        or "[tool.pytest" in _text(root, "pyproject.toml")
        or "[tool:pytest]" in _text(root, "setup.cfg")
    )
    if not pytest_cfg:
        for _base, _dirs, files in os.walk(os.path.join(root, "tests")):
            if any(f.startswith("test_") and f.endswith(".py") for f in files):
                pytest_cfg = True
                break
    if pytest_cfg:
        return {"arm": "python", "test": ["python3", "-m", "pytest", "-q"],
                "install": None}

    if _has(root, "Cargo.toml"):
        return {"arm": "cargo", "test": ["cargo", "test"], "install": None}
    if _has(root, "go.mod"):
        return {"arm": "go", "test": ["go", "test", "./..."], "install": None}
    return {"arm": "none", "test": None, "install": None}


def main(argv):
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    field = argv[2] if len(argv) > 2 else "json"
    try:
        d = detect(argv[1])
    except ValueError as e:
        print("[project-tests] %s" % e, file=sys.stderr)
        return 2
    if field == "arm":
        sys.stdout.write(d["arm"])
    elif field in ("install", "test"):
        for a in d[field] or []:
            sys.stdout.write(a + "\0")
    elif field == "display":
        sys.stdout.write(" ".join(d["test"] or []))
    else:
        print(json.dumps(d))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
