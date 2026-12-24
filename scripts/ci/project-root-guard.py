#!/usr/bin/env python3
"""project-root-guard.py -- no script works out the project root on its own.

In layout 2 the engine sits in <project>/.fulcrumaxe/engine/, so "one or two
levels above this file" is the engine, not the project. Project data
(.autonomous-team/, .claude/, CLAUDE.md, epics/, git on the user's repo) must
come from scripts/lib/project-root.sh or fx_engine/project_paths.py.

A violation is a code line that takes a root derived from the file's own
location and uses it as the project: joins a project path onto it, gives it to
`git -C`, `cd`, `cwd=` or a --repo-root style flag.

Known violations are listed in scripts/fixtures/project_root_offenders.txt, one
per line: `<count> <path> <reason>`. The list only shrinks: more violations
than listed fail, and fewer fail too, so a fixed file has to come off.

    python3 scripts/ci/project-root-guard.py           # check
    python3 scripts/ci/project-root-guard.py --list    # print every violation
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = ROOT / "scripts" / "fixtures" / "project_root_offenders.txt"
SCOPE = ("scripts", "hooks", "fx_engine")
# Tests and engine-repository tooling never run in an installed project.
SKIP = re.compile(r"(^|/)(tests?|testsupport|fixtures|ci|engine-sync|rename)/|(^|/)(test[_-]|conftest)")
# The resolvers themselves.
RESOLVERS = {
    "scripts/lib/fx-paths.sh", "scripts/lib/project-root.sh",
    "fx_engine/fx_paths.py", "fx_engine/project_paths.py",
}

PROJECT = r"(?:\.autonomous-team|\.claude|CLAUDE\.md|epics|\.github|\.gitignore|\.git)(?![A-Za-z0-9_-])"

SH_ASSIGN = re.compile(r"^\s*(?:(?:local|export|readonly)\s+)?([A-Za-z_]\w*)=(.*)$")
SH_SELF = re.compile(r"BASH_SOURCE|\$0\b|\$\{0\}|SCRIPT_DIR|_LIB_DIR|HOOK_DIR|_SELF_DIR")
PY_ASSIGN = re.compile(r"^\s*([A-Za-z_]\w*)\s*(?::\s*[\w\[\]. ]+)?=(?!=)\s*(.*)$")
PY_SELF = re.compile(r"__file__.*(?:\.parent|\.parents\[|dirname\(.*dirname)")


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
    if not roots:
        return []
    v = r"\$\{?(?:%s)\b\}?" % "|".join(sorted(roots))
    bad = re.compile(
        r'%(v)s["\']?/["\']?%(p)s'
        r'|git\s+-C\s+["\']?%(v)s'
        r'|(?:^|[;&|(]\s*)cd\s+["\']?%(v)s["\']?\s*(?:$|[;&|)])'
        r'|--(?:repo-root|repo-path|root|project-root|path)[ =]["\']?%(v)s["\']?(?:\s|$|\))'
        % {"v": v, "p": PROJECT}
    )
    return [i for i, line in enumerate(lines, 1) if not line.lstrip().startswith("#") and bad.search(line)]


def py_violations(lines: list[str]) -> list[int]:
    roots: set[str] = set()
    for line in lines:
        m = PY_ASSIGN.match(line)
        if m and PY_SELF.search(m.group(2)):
            roots.add(m.group(1))
    if not roots:
        return []
    v = r"(?<![\w.])(?:%s)(?!\w)" % "|".join(sorted(roots))
    bad = re.compile(
        r'%(v)s\)?\s*/\s*f?["\']%(p)s'
        r'|join\(\s*(?:str\()?%(v)s\)?\s*,\s*f?["\']%(p)s'
        r'|cwd\s*=\s*(?:str\()?%(v)s'
        r'|["\']-C["\']\s*,\s*(?:str\()?%(v)s'
        % {"v": v, "p": PROJECT}
    )
    return [i for i, line in enumerate(lines, 1) if not line.lstrip().startswith("#") and bad.search(line)]


def scan() -> dict[str, list[int]]:
    out = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", *SCOPE], check=True, capture_output=True
    ).stdout.decode("utf-8", "surrogateescape")
    files = [f for f in out.split("\0") if f.endswith((".sh", ".py")) and not SKIP.search(f) and f not in RESOLVERS]
    if not files:
        sys.exit("project-root-guard: found no files to scan")
    found = {}
    for rel in sorted(files):
        lines = (ROOT / rel).read_text(encoding="utf-8", errors="replace").split("\n")
        hits = (sh_violations if rel.endswith(".sh") else py_violations)(lines)
        if hits:
            found[rel] = hits
    return found


def read_baseline() -> dict[str, int]:
    out: dict[str, int] = {}
    for n, line in enumerate(BASELINE.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split(maxsplit=2)
        if len(parts) != 3 or not parts[0].isdigit() or int(parts[0]) < 1 or parts[1] in out:
            sys.exit(f"project-root-guard: {BASELINE.name}:{n}: need '<count> <path> <reason>', once per path")
        out[parts[1]] = int(parts[0])
    return out


def self_check() -> None:
    """The rules must still catch the shapes that broke real installs."""
    sh = ['R="$(cd "$SCRIPT_DIR/.." && pwd)"', 'cat "$R/.autonomous-team/x"', 'cd "$R"',
          'git -C "$R" log', 'bash "$R/scripts/x.sh"']
    py = ["ROOT = Path(__file__).resolve().parent.parent", 'p = ROOT / ".claude" / "settings.json"',
          'run(["git"], cwd=ROOT)', 'q = ROOT / "scripts"']
    if sh_violations(sh) != [2, 3, 4] or py_violations(py) != [2, 3]:
        sys.exit("project-root-guard: self-check failed; the detection rules are broken")


def main(argv: list[str]) -> int:
    self_check()
    found = scan()
    if "--list" in argv:
        for rel, hits in found.items():
            text = (ROOT / rel).read_text(encoding="utf-8", errors="replace").split("\n")
            for i in hits:
                print(f"{rel}:{i}: {text[i - 1].strip()}")
        return 0
    known = read_baseline()
    failed = []
    for rel in sorted(set(found) | set(known)):
        have, listed = len(found.get(rel, [])), known.get(rel, 0)
        if have > listed:
            where = ", ".join(str(i) for i in found[rel])
            failed.append(f"{rel}: {have} use(s) of a self-derived root as the project, {listed} listed (lines {where}). "
                          "Use scripts/lib/project-root.sh or fx_engine/project_paths.py.")
        elif have < listed:
            failed.append(f"{rel}: listed with {listed}, has {have}. Lower or remove its line in {BASELINE.name}.")
    for msg in failed:
        print(f"FAIL: {msg}")
    total = sum(len(h) for h in found.values())
    print(f"project-root-guard: {'FAIL' if failed else 'OK'} ({total} known use(s) in {len(found)} file(s))")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
