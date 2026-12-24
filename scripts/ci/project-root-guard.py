#!/usr/bin/env python3
"""project-root-guard.py -- project data is found through the shared resolver.

In layout 2 the engine sits in <project>/.fulcrumaxe/engine/, so "one or two
levels above this file" is the engine, not the project.

Rule: a runtime file whose code names project data (.autonomous-team, .claude,
CLAUDE.md, .fulcrumaxe) takes its root from the shared resolver
(scripts/lib/project-root.sh, fx_engine/project_paths.py or fx_paths.py). A file
that names project data and never calls it counts 1. On top of that, each line
that uses a root derived from the file's own location as the project (joins a
project path onto it, `git -C`, `cd`, `cwd=`, --repo-root) counts 1, whether or
not the file also calls the resolver.

A line that really means the engine's own file says so, with a reason:
    ... # fx-engine-owned: ships with the engine

Known offenders are listed in scripts/fixtures/project_root_offenders.txt as
`<count> <path> <reason>`. More than listed fails, and fewer fails too, so a
fixed file has to come off. In a pull request (GITHUB_BASE_REF, or --base REF)
no list in LISTS may grow compared with the base branch.

    python3 scripts/ci/project-root-guard.py [--base REF | --list]
"""
from __future__ import annotations

import ast
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = "scripts/fixtures/project_root_offenders.txt"
# Shrink-only lists and how many leading fields are (key..., count) in each.
LISTS = {
    BASELINE: lambda f: (f[1], int(f[0])),
    "tests/installed_text_paths.known": lambda f: (f"{f[0]} {f[2]}", int(f[1])),
    "tests/day_walk.known": lambda f: (f"{f[0]} {f[1]}", 1),
}
SCOPE = ("scripts", "hooks", "fx_engine")
# Tests and engine-repository tooling never run in an installed project.
SKIP = re.compile(r"(^|/)(tests?|testsupport|fixtures|ci|engine-sync|rename)/|(^|/)(test[_-]|conftest)")
# The resolvers themselves.
RESOLVERS = {
    "scripts/lib/fx-paths.sh", "scripts/lib/project-root.sh",
    "fx_engine/fx_paths.py", "fx_engine/project_paths.py",
}

PROJECT = r"(?:\.autonomous-team|\.claude|CLAUDE\.md|epics|\.github|\.gitignore|\.git)(?![A-Za-z0-9_-])"
NAMES_DATA = re.compile(r"\.autonomous-team(?![\w-])|\.claude(?![\w-])|CLAUDE\.md|\.fulcrumaxe(?![\w-])")
SH_RESOLVER = re.compile(r"\b(?:fx_project_root|fx_main_root|fx_trusted_main_root|fx_require_project_root|FX_PROJECT_ROOT)\b")
PY_RESOLVER = re.compile(r"\b(?:project_paths|fx_paths)\b")
MARKER = re.compile(r"#\s*fx-engine-owned\b(.*)$")

SH_ASSIGN = re.compile(r"^\s*(?:(?:local|export|readonly)\s+)?([A-Za-z_]\w*)=(.*)$")
SH_SELF = re.compile(r"BASH_SOURCE|\$0\b|\$\{0\}|SCRIPT_DIR|_LIB_DIR|HOOK_DIR|_SELF_DIR")
PY_ASSIGN = re.compile(r"^\s*([A-Za-z_]\w*)\s*(?::\s*[\w\[\]. ]+)?=(?!=)\s*(.*)$")
PY_SELF = re.compile(r"__file__.*(?:\.parent|\.parents\[|dirname\(.*dirname)")


def code_lines(rel: str, text: str) -> list[str]:
    """The file's lines with comments, docstrings and marked lines blanked."""
    lines = text.split("\n")
    if rel.endswith(".py"):
        try:
            tree = ast.parse(text)
        except SyntaxError as e:
            sys.exit(f"project-root-guard: cannot parse {rel}: {e}")
        for node in ast.walk(tree):
            if isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                for i in range(node.lineno - 1, node.end_lineno):
                    lines[i] = ""
    return ["" if line.lstrip().startswith("#") or MARKER.search(line) else line for line in lines]


def sh_violations(lines: list[str]) -> list[int]:
    roots: set[str] = set()
    for line in lines:
        m = SH_ASSIGN.match(line)
        if not m:
            continue
        name, value = m.group(1), m.group(2)
        if ".." in value and SH_SELF.search(value):
            roots.add(name)
        elif any(re.fullmatch(r'["\']?\$\{?%s\}?["\']?' % r, value.strip()) for r in roots):
            roots.add(name)
    pattern = r"(?:BASH_SOURCE|SCRIPT_DIR|_LIB_DIR|\$0\b)[^ ]*/\.\./[\"']?" + PROJECT
    if roots:
        v = r"\$\{?(?:%s)\b\}?" % "|".join(sorted(roots))
        pattern += (
            r'|%(v)s["\']?/["\']?%(p)s'
            r'|git\s+-C\s+["\']?%(v)s'
            r'|(?:^|[;&|(]\s*)cd\s+["\']?%(v)s["\']?\s*(?:$|[;&|)])'
            r'|--(?:repo-root|repo-path|root|project-root|path)[ =]["\']?%(v)s["\']?(?:\s|$|\))'
            % {"v": v, "p": PROJECT}
        )
    bad = re.compile(pattern)
    return [i for i, line in enumerate(lines, 1) if bad.search(line)]


def py_violations(lines: list[str]) -> list[int]:
    roots: set[str] = set()
    for line in lines:
        m = PY_ASSIGN.match(line)
        if m and PY_SELF.search(m.group(2)):
            roots.add(m.group(1))
    # A project path joined straight onto a __file__ expression, no variable.
    pattern = r"__file__.*(?:\.parent|dirname).*[\"']" + PROJECT
    if roots:
        v = r"(?<![\w.])(?:%s)(?!\w)" % "|".join(sorted(roots))
        pattern += (
            r'|%(v)s\)?\s*/\s*f?["\']%(p)s'
            r'|join\(\s*(?:str\()?%(v)s\)?\s*,\s*f?["\']%(p)s'
            r'|cwd\s*=\s*(?:str\()?%(v)s'
            r'|["\']-C["\']\s*,\s*(?:str\()?%(v)s'
            % {"v": v, "p": PROJECT}
        )
    bad = re.compile(pattern)
    return [i for i, line in enumerate(lines, 1) if bad.search(line)]


def offences(rel: str, text: str) -> list[str]:
    lines = code_lines(rel, text)
    shell = rel.endswith(".sh")
    out = [f"line {i}: self-derived root used as the project" for i in (sh_violations if shell else py_violations)(lines)]
    named = [i for i, line in enumerate(lines, 1) if NAMES_DATA.search(line)]
    if named and not any((SH_RESOLVER if shell else PY_RESOLVER).search(line) for line in lines):
        out.append(f"line {named[0]}: names project data and never calls the resolver")
    return out


def scan() -> tuple[dict[str, list[str]], int]:
    out = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", *SCOPE], check=True, capture_output=True
    ).stdout.decode("utf-8", "surrogateescape")
    files = [f for f in out.split("\0") if f.endswith((".sh", ".py")) and not SKIP.search(f) and f not in RESOLVERS]
    if not files:
        sys.exit("project-root-guard: found no files to scan")
    found, markers = {}, 0
    for rel in sorted(files):
        text = (ROOT / rel).read_text(encoding="utf-8", errors="replace")
        for n, line in enumerate(text.split("\n"), 1):
            m = MARKER.search(line)
            if m:
                if len(m.group(1).strip(" :-")) < 8:
                    sys.exit(f"project-root-guard: {rel}:{n}: fx-engine-owned needs a reason")
                markers += 1
        hits = offences(rel, text)
        if hits:
            found[rel] = hits
    return found, markers


def parse_list(name: str, text: str) -> dict[str, int]:
    out: dict[str, int] = {}
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        try:
            fields = line.split()
            key, count = LISTS[name](fields)
            if len(fields) < 3 or count < 1 or key in out:
                raise ValueError
        except (ValueError, IndexError):
            sys.exit(f"project-root-guard: {name}:{n}: malformed or repeated entry")
        out[key] = count
    return out


def git(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True)


def grown(base: str) -> list[str]:
    """Entries that are new or larger than on `base`. A list absent there is new."""
    if git("rev-parse", "--verify", "--quiet", f"{base}^{{commit}}").returncode != 0:
        sys.exit(f"project-root-guard: cannot read the base ref {base}")
    out = []
    for name in LISTS:
        before = git("show", f"{base}:{name}")
        now = ROOT / name
        if before.returncode != 0 or not now.is_file():
            continue
        old = parse_list(name, before.stdout)
        for key, count in parse_list(name, now.read_text(encoding="utf-8")).items():
            if count > old.get(key, 0):
                out.append(f"{name}: '{key}' grew from {old.get(key, 0)} to {count}; these lists only shrink")
    return out


def base_ref(argv: list[str]) -> str | None:
    if "--base" in argv:
        return argv[argv.index("--base") + 1]
    branch = os.environ.get("GITHUB_BASE_REF")
    if not branch:
        return None
    # CI checks out without history, so fetch the base branch tip.
    if git("fetch", "--quiet", "--depth=1", "origin", branch).returncode != 0:
        sys.exit(f"project-root-guard: cannot fetch the base branch {branch}")
    return "FETCH_HEAD"


def main(argv: list[str]) -> int:
    found, markers = scan()
    if "--list" in argv:
        for rel, hits in found.items():
            for hit in hits:
                print(f"{rel}: {hit}")
        return 0
    known = parse_list(BASELINE, (ROOT / BASELINE).read_text(encoding="utf-8"))
    failed = []
    for rel in sorted(set(found) | set(known)):
        have, listed = len(found.get(rel, [])), known.get(rel, 0)
        if have > listed:
            failed.append(f"{rel}: {have} offence(s), {listed} listed. Use scripts/lib/project-root.sh or "
                          f"fx_engine/project_paths.py. ({'; '.join(found[rel])})")
        elif have < listed:
            failed.append(f"{rel}: listed with {listed}, has {have}. Lower or remove its line in {BASELINE}.")
    base = base_ref(argv)
    if base:
        failed += grown(base)
    for msg in failed:
        print(f"FAIL: {msg}")
    total = sum(len(h) for h in found.values())
    print(f"project-root-guard: {'FAIL' if failed else 'OK'} ({total} known offence(s) in {len(found)} file(s), "
          f"{markers} engine-owned marker(s), {'compared with ' + base if base else 'no base to compare'})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
