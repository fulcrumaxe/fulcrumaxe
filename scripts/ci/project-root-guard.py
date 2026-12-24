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

A shell file that moves into the project, and each library it sources, must not
call an engine file by a relative path (scripts/..., fx_engine/..., hooks/...).

A file that does call the resolver stays listed while it still reaches the
project another way: cd or pushd above its own folder, dirname of its own
folder, two-step os.path.dirname, or a cwd-relative .autonomous-team/.claude path.

A line that really means the engine's own file says so, with a reason:
    ... # fx-engine-owned: ships with the engine
A line that only names a project folder in text shown to a person says:
    ... # fx-message-only: help text
The first is still followed when it assigns a root; the second only stops the
line from counting as a use of project data.

Known offenders are listed in scripts/fixtures/project_root_offenders.txt as
`<count> <path> <reason>`. More than listed fails, and fewer fails too, so a
fixed file has to come off. In a pull request (GITHUB_BASE_REF, or --base REF)
no list in LISTS may grow compared with the base branch, and neither may the
number of markers. A moved file (git mv) keeps its entry. When the guard itself
starts seeing more, raise N in the list's `# rebaseline N: <why>` line: that
change, and only that one, may grow the offender list and the markers.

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
MARKER_ERE = r"#[[:space:]]*fx-(engine-owned|message-only)"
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
SH_RESOLVER = re.compile(r"\b(?:fx_project_root|fx_main_root|fx_trusted_main_root|fx_require_project_root|fx_own_project_root|FX_PROJECT_ROOT)\b")
PY_RESOLVER = re.compile(r"\b(?:project_paths|fx_paths)\b")
MARKER = re.compile(r"#\s*fx-(?:engine-owned|message-only)\b(.*)$")
MESSAGE_ONLY = re.compile(r"#\s*fx-message-only\b")
REBASELINE = re.compile(r"^#\s*rebaseline\s+(\d+):\s*\S.{7,}$", re.M)

SH_ASSIGN = re.compile(r"^\s*(?:(?:local|export|readonly)\s+)?([A-Za-z_]\w*)=(.*)$")
SH_SELF = re.compile(r"BASH_SOURCE|\$0\b|\$\{0\}|SCRIPT_DIR|_LIB_DIR|HOOK_DIR|_SELF_DIR")
PY_ASSIGN = re.compile(r"^\s*([A-Za-z_]\w*)\s*(?::\s*[\w\[\]. ]+)?=(?!=)\s*(.*)$")
PY_SELF = re.compile(r"__file__.*(?:\.parent|\.parents\[)|dirname\(.*dirname\(.*__file__")
_DOT = r"(?:\./)?\.(?:autonomous-team|claude)"
# A project path opened relative to wherever the process happens to be.
PY_RELATIVE = re.compile(
    r"(?:\bopen|\bPath|\bexists|\bisfile|\bisdir|\blistdir|\bmakedirs|\bglob)\(\s*f?[\"']" + _DOT + r"(?![\w-])"
    r"|^\s*[A-Za-z_]\w*\s*=\s*f?[\"']" + _DOT + "/")
SH_RELATIVE = re.compile(r"(?:^|[\s=<>])[\"']?" + _DOT + "/")
SH_MESSAGE = re.compile(r"^\s*(?:echo|printf|info|warn|log|die|fail)\b(?!.*>\s*[\"']?" + _DOT + ")")
# The shell file moved into the project, so its relative paths are the project's.
SH_IN_PROJECT = re.compile(r"\bcd\s+[\"']?\$\(?\{?(?:fx_\w*root|FX_PROJECT_ROOT|OWN_ROOT|PROJECT_ROOT)\b")


# An engine file named relative to the working directory. Once a script has moved
# into the project that path is the project's, where layout 2 has no engine.
ENGINE_CALL = re.compile(r"(?<![\w./$}\-])(?:\./)?(?:scripts|fx_engine|hooks)/[\w./-]+\.(?:sh|py)\b")
SH_TOPLEVEL = re.compile(r'^\s*([A-Za-z_]\w*)="?\$\(git rev-parse --show-toplevel')
SH_SOURCE = re.compile(r"(?:^\s*|[;&|]\s*)(?:source|\.)\s+\S*?([\w-]+\.sh)\b")
# A script started as a child process keeps the caller's working directory.
SH_CHILD = re.compile(r"\$\{?\w+\}?[\w./{}$-]*?/([\w-]+\.sh)\b")
SH_HEREDOC = re.compile(r"(?<!<)<<-?\s*\\?[\"']?([A-Za-z_]\w*)")


def moves_into_project(lines: list[str]) -> bool:
    if any(SH_IN_PROJECT.search(line) for line in lines):
        return True
    names = [m.group(1) for m in map(SH_TOPLEVEL.match, lines) if m]
    return bool(names) and any(re.search(r'^\s*cd\s+"?\$\{?(?:%s)\b' % "|".join(names), line) for line in lines)


def relative_engine_calls(code: dict[str, list[str]]) -> dict[str, int]:
    """First offending line per shell file that runs in the project: one that
    moves there itself, or a script such a file sources or starts. Text shown to a person
    or written to a heredoc is not a call."""
    inside = {rel for rel, lines in code.items() if moves_into_project(lines)}
    queue = list(inside)
    while queue:
        for line in code[queue.pop()]:
            sourced = SH_SOURCE.search(line)
            ends = ["/lib/" + sourced.group(1)] if sourced else []
            if not SH_MESSAGE.search(line):
                ends += ["/" + name for name in SH_CHILD.findall(line)]
            for other in code if ends else ():
                if other.endswith(tuple(ends)) and other not in inside:
                    inside.add(other)
                    queue.append(other)
    found = {}
    for rel in sorted(inside):
        heredoc = None
        for n, line in enumerate(code[rel], 1):
            if heredoc:
                heredoc = None if line.strip() == heredoc else heredoc
                continue
            opened = SH_HEREDOC.search(line)
            heredoc = opened.group(1) if opened else None
            if ENGINE_CALL.search(line) and not SH_MESSAGE.search(line) and not MARKER.search(line):
                found[rel] = n
                break
    return found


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
    return ["" if line.lstrip().startswith("#") else line for line in lines]


# dirname of the script's own folder, or twice over: a folder above the script.
SH_PARENT = re.compile(r"dirname\s+[\"']?\$\{?(?:SCRIPT_DIR|_LIB_DIR|HOOK_DIR|_SELF_DIR)\b|dirname .*dirname .*(?:BASH_SOURCE|\$0\b)")
# cd or pushd above the script's folder that stays in effect (not inside $( )).
SH_CD_UP = (r"(?:^\s*|;\s*|&&\s*|\|\|\s*|(?<!\$)\(\s*)(?:cd|pushd)\s+[^;&|]*"
            r"(?:(?:BASH_SOURCE|SCRIPT_DIR|_LIB_DIR)[^;&|]*\.\.|dirname\s+[\"']?\$\{?(?:SCRIPT_DIR|_LIB_DIR)\b)")


def sh_violations(lines: list[str]) -> list[int]:
    roots: set[str] = set()
    for line in lines:
        m = SH_ASSIGN.match(line)
        if not m:
            continue
        name, value = m.group(1), m.group(2)
        if (".." in value and SH_SELF.search(value)) or SH_PARENT.search(value):
            roots.add(name)
        elif any(re.fullmatch(r'["\']?\$\{?%s\}?["\']?' % r, value.strip()) for r in roots):
            roots.add(name)
    pattern = r"(?:BASH_SOURCE|SCRIPT_DIR|_LIB_DIR|\$0\b)[^ ]*/\.\./[\"']?" + PROJECT + "|" + SH_CD_UP
    if roots:
        v = r"\$\{?(?:%s)\b\}?" % "|".join(sorted(roots))
        pattern += (
            r'|%(v)s["\']?/["\']?%(p)s'
            r'|git\s+-C\s+["\']?%(v)s'
            r'|(?:^|[;&|(]\s*)(?:cd|pushd)\s+["\']?%(v)s["\']?\s*(?:$|[;&|)])'
            r'|--(?:repo-root|repo-path|root|project-root|path)[ =]["\']?%(v)s["\']?(?:\s|$|\))'
            % {"v": v, "p": PROJECT}
        )
    bad = re.compile(pattern)
    return [i for i, line in enumerate(lines, 1) if bad.search(line)]


def py_violations(lines: list[str]) -> list[int]:
    roots: set[str] = set()
    own: set[str] = set()  # names holding the file's own path or folder
    for line in lines:
        m = PY_ASSIGN.match(line)
        if not m:
            continue
        name, value = m.group(1), m.group(2)
        if PY_SELF.search(value):
            roots.add(name)
        elif own and re.search(r"(?:dirname\(\s*(?:%(o)s)\b|(?<![\w.])(?:%(o)s)\.parents?\b)" % {"o": "|".join(own)}, value):
            roots.add(name)
        if "__file__" in value:
            own.add(name)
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
    marked = {i for i, line in enumerate(lines, 1) if MARKER.search(line)}
    message = {i for i in marked if MESSAGE_ONLY.search(lines[i - 1])}
    # Roots are collected from every line; a marker only excuses its own line.
    out = [f"line {i}: self-derived root used as the project"
           for i in (sh_violations if shell else py_violations)(lines) if i not in marked - message]
    named = [i for i, line in enumerate(lines, 1) if i not in marked and NAMES_DATA.search(line)]
    if not named:
        return out
    if not any((SH_RESOLVER if shell else PY_RESOLVER).search(line) for line in lines):
        out.append(f"line {named[0]}: names project data and never calls the resolver")
    elif not (shell and any(SH_IN_PROJECT.search(line) for line in lines)):
        relative = [i for i in named if (SH_RELATIVE.search(lines[i - 1]) and not SH_MESSAGE.search(lines[i - 1])
                                         if shell else PY_RELATIVE.search(lines[i - 1]))]
        if relative:
            out.append(f"line {relative[0]}: opens a project path relative to the working directory")
    return out


def scan() -> tuple[dict[str, list[str]], int]:
    out = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "-z", "--", *SCOPE], check=True, capture_output=True
    ).stdout.decode("utf-8", "surrogateescape")
    files = [f for f in out.split("\0") if scanned(f)]
    if not files:
        sys.exit("project-root-guard: found no files to scan")
    found, markers, shell = {}, 0, {}
    for rel in sorted(files):
        text = (ROOT / rel).read_text(encoding="utf-8", errors="replace")
        if rel.endswith(".sh"):
            shell[rel] = code_lines(rel, text)
        for n, line in enumerate(text.split("\n"), 1):
            m = MARKER.search(line)
            if m:
                if len(m.group(1).strip(" :-")) < 8:
                    sys.exit(f"project-root-guard: {rel}:{n}: an fx- marker needs a reason")
                markers += 1
        hits = offences(rel, text)
        if hits:
            found[rel] = hits
    for rel, n in relative_engine_calls(shell).items():
        found.setdefault(rel, []).append(
            f"line {n}: calls an engine file by a relative path from inside the project")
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


def scanned(rel: str) -> bool:
    return rel.endswith((".sh", ".py")) and not SKIP.search(rel) and rel not in RESOLVERS


def rebaseline(text: str) -> int:
    return max((int(n) for n in REBASELINE.findall(text)), default=0)


def grown(base: str, markers: int) -> list[str]:
    """What is new or larger than on `base`. A list absent there is new."""
    if git("rev-parse", "--verify", "--quiet", f"{base}^{{commit}}").returncode != 0:
        sys.exit(f"project-root-guard: cannot read the base ref {base}")
    out = []
    allowed = False
    moved = {}  # new path -> the path it had on the base
    for row in git("diff", "--name-status", "-M", base, "--", *SCOPE).stdout.splitlines():
        fields = row.split("\t")
        if fields[0].startswith("R") and len(fields) == 3:
            moved[fields[2]] = fields[1]
    for name in LISTS:
        before = git("show", f"{base}:{name}")
        now = ROOT / name
        if before.returncode != 0 or not now.is_file():
            continue
        old = parse_list(name, before.stdout)
        text = now.read_text(encoding="utf-8")
        if name == BASELINE and rebaseline(text) > rebaseline(before.stdout):
            allowed = True
            print(f"project-root-guard: rebaseline {rebaseline(text)}: {name} and the markers may grow once")
            continue
        for key, count in parse_list(name, text).items():
            if count > old.get(key, old.get(moved.get(key), 0)):
                out.append(f"{name}: '{key}' grew from {old.get(key, 0)} to {count}; these lists only shrink")
    if not allowed and git("cat-file", "-e", f"{base}:{BASELINE}").returncode == 0:
        before = git("grep", "-E", MARKER_ERE, base, "--", *SCOPE).stdout.splitlines()
        had = sum(1 for row in before if scanned(row.split(":", 2)[1]))
        if markers > had:
            out.append(f"fx- markers grew from {had} to {markers}; fix the line, or rebaseline with the reason")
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
        failed += grown(base, markers)
    for msg in failed:
        print(f"FAIL: {msg}")
    total = sum(len(h) for h in found.values())
    print(f"project-root-guard: {'FAIL' if failed else 'OK'} ({total} known offence(s) in {len(found)} file(s), "
          f"{markers} marker(s), {'compared with ' + base if base else 'no base to compare'})")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
