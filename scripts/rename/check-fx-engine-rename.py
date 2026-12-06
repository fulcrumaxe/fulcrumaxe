#!/usr/bin/env python3
"""check-fx-engine-rename.py -- prove the `backend` -> `fx_engine` rename is
complete and purely mechanical. Re-runnable on any head.

    python3 scripts/rename/check-fx-engine-rename.py                 # tree check
    python3 scripts/rename/check-fx-engine-rename.py --base REF      # + mechanical diff vs REF
    python3 scripts/rename/check-fx-engine-rename.py --base REF --reproduce
                                                                 # + re-run the codemod on REF

Checks, in order (each prints PASS or FAIL lines; exit 1 if any FAIL):

  1. layout     there is no top-level backend/ directory; fx_engine/ exists and
                has no __init__.py (it stays a namespace package, as backend was).
  2. residue    no tracked text file still names the Python package `backend`
                in an import, a dotted module path, a `-m` call, a path ending
                in /backend, or a quoted "backend" -- except the entries in
                fx-engine-rename-allowlist.json, each with a reason. An
                allowlist entry that matches nothing is stale and fails.
  3. imports    scripts/ci/backend-import-smoke.py imports every fx_engine
                module and every scripts/lib module.
  4. mechanical (with --base REF) every file differs from REF only by the
                rename: replacing `fx_engine` with `backend` in the new file
                (and its path) gives the old file byte for byte. Files that
                did not exist at REF may only be the three rename tools.
                The two generated files are checked by their own generators.
  5. reproduce  (with --base REF --reproduce) the codemod, run on a scratch
                copy of REF, produces exactly this tree.
"""
from __future__ import annotations

import argparse
import fnmatch
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OLD, NEW = "backend", "fx_engine"
TOOLS = [
    "scripts/rename/rename-backend-to-fx-engine.py",
    "scripts/rename/check-fx-engine-rename.py",
    "scripts/rename/fx-engine-rename-allowlist.json",
]
GENERATED = ["docs/dev/repo-root-classification.md", "engine/manifest.json"]
ALLOWLIST = ROOT / "scripts/rename/fx-engine-rename-allowlist.json"

B = r"(?:(?<![A-Za-z0-9_.\-])|(?<=\\n)|(?<=\\t))"
EXT = r"(?:ts|tsx|js|jsx|json|md|sh|ya?ml|txt|toml)"
# Independent of the codemod's own rules: each is a shape in which `backend`
# can still be the Python package.
RESIDUE = {
    "import": re.compile(r"(?:from|import)(?:\s+|\\s\+)backend(?![\w-])"),
    "regex-fragment": re.compile(B + r"backend(?:\[(?:\./|/\\\\)\]|\\\.\))"),
    "path-component": re.compile(B + r"(?<!tests/)backend/"),
    "path-end": re.compile(r"(?<=/)(?<!tests/)backend(?=[\"'`)\]}\s:,;]|$)"),
    "dotted": re.compile(B + r"backend\.(?!" + EXT + r"\b)[A-Za-z_*{<$]"),
    "regex-dotted": re.compile(B + r"backend\\\."),
    "-m": re.compile(r"-m(?: |\\s\+)backend(?![\w-])"),
    "quoted": re.compile(r"[\"']backend\.?[\"']"),
    "cov-source": re.compile(r"--cov=backend\b|^source = backend$", re.M),
    "ci-job": re.compile(r"backend \(import-smoke\)|^  backend:$", re.M),
    "guard-script-name": re.compile(B + r"backend-(?:import-smoke|module-cwd)"),
    "tests-dir": re.compile(r"tests/backend\b"),
    "dir-list": re.compile(B + r"backend (?:scripts|hooks|dashboard|tui|templates|loop-bootstrap)\b"
                           r"|[(|]backend\|"),
}

fails = 0
LIMIT = 40


def say(ok: bool, msg: str) -> None:
    global fails
    if not ok:
        fails += 1
    print(("PASS " if ok else "FAIL ") + msg)


def git(*a: str, cwd: Path = ROOT, text: bool = True):
    r = subprocess.run(["git", *a], cwd=cwd, check=True, capture_output=True)
    return r.stdout.decode("utf-8", "replace") if text else r.stdout


def tracked(cwd: Path = ROOT) -> list[str]:
    return [f for f in git("ls-files", "-z", cwd=cwd).split("\0") if f]


def read_text(p: Path):
    try:
        return p.read_bytes().decode("utf-8")
    except (UnicodeDecodeError, OSError):
        return None


def check_layout() -> None:
    say(not (ROOT / OLD).exists(), f"no top-level {OLD}/ directory")
    say((ROOT / NEW).is_dir(), f"{NEW}/ exists")
    say(not (ROOT / NEW / "__init__.py").exists(), f"{NEW}/ has no __init__.py (namespace package, as before)")


def check_residue() -> None:
    allow = json.loads(ALLOWLIST.read_text()) if ALLOWLIST.exists() else {"entries": []}
    entries = allow["entries"]
    for e in entries:
        assert e.get("reason"), f"allowlist entry without a reason: {e}"
        assert e.get("kind") in RESIDUE, f"unknown kind in allowlist entry: {e}"
        e["_rx"] = re.compile(e["line_regex"])
        e["_hits"] = 0
    bad = []
    for f in tracked():
        if f in TOOLS:
            continue
        p = ROOT / f
        if p.is_symlink() or not p.is_file():
            continue
        t = read_text(p)
        if t is None:
            continue
        lines = t.split("\n")
        for i, line in enumerate(lines, 1):
            if OLD not in line:
                continue
            kinds = [k for k, rx in RESIDUE.items() if rx.search(line)]
            if not kinds:
                continue
            # every shape found on the line must be covered by an allowlist
            # entry of that kind, so an allowed line cannot hide a real import
            used = []
            for k in kinds:
                for e in entries:
                    if e["kind"] == k and fnmatch.fnmatch(f, e["path"]) and e["_rx"].search(line):
                        used.append(e)
                        break
                else:
                    bad.append(f"{f}:{i}: [{k}] {line.strip()[:120]}")
            for e in used:
                e["_hits"] += 1
    say(not bad, f"no remaining `{OLD}` package reference outside the allowlist ({len(bad)} found)")
    for b in bad[:LIMIT]:
        print("     " + b)
    if len(bad) > LIMIT:
        print(f"     ... and {len(bad) - LIMIT} more (--all lists every one)")
    stale = [e for e in entries if e["_hits"] == 0]
    say(not stale, f"every allowlist entry is still needed ({len(stale)} stale)")
    for e in stale:
        print(f"     stale: {e['path']} /{e['line_regex']}/")
    print(f"     allowlist: {len(entries)} entries, {sum(e['_hits'] for e in entries)} lines")


def check_imports() -> None:
    smoke = ROOT / "scripts/ci/backend-import-smoke.py"
    if not (ROOT / NEW).is_dir():
        say(False, "import smoke skipped: no fx_engine/")
        return
    r = subprocess.run([sys.executable, str(smoke)], cwd=ROOT, capture_output=True, text=True)
    tail = (r.stdout + r.stderr).strip().splitlines()[-1:] or [""]
    say(r.returncode == 0, f"package imports (backend-import-smoke.py): {tail[0][:100]}")
    r = subprocess.run([sys.executable, "-c", "import fx_engine.server, fx_engine.api"],
                       cwd=ROOT, capture_output=True, text=True)
    say(r.returncode == 0, "python3 -c 'import fx_engine.server, fx_engine.api' from the repo root"
        + ("" if r.returncode == 0 else f": {r.stderr.strip()[-200:]}"))
    r = subprocess.run([sys.executable, "-c", "import backend"], cwd=ROOT, capture_output=True, text=True)
    say(r.returncode != 0, "`import backend` no longer resolves (no shim)")


def reverse(s: str) -> str:
    return s.replace(NEW, OLD)


def check_mechanical(base: str) -> None:
    old_files = {}
    for line in git("ls-tree", "-r", "-z", "--full-tree", base).split("\0"):
        if line:
            meta, path = line.split("\t", 1)
            old_files[path] = meta.split()[2]
    new_files = set(tracked())
    problems = []
    added = [f for f in new_files if reverse(f) not in old_files]
    extra = [f for f in added if f not in TOOLS]
    if extra:
        problems.append(f"{len(extra)} files not present at {base}: {extra[:5]}")
    missing = [p for p in old_files if (NEW + p[len(OLD):] if p.startswith(OLD + "/") else p) not in new_files]
    if missing:
        problems.append(f"{len(missing)} files at {base} have no counterpart: {missing[:5]}")
    changed_files = renamed = 0
    nonmech = []
    for f in sorted(new_files):
        if f in TOOLS or f in GENERATED:
            continue
        op = reverse(f)
        if op not in old_files:
            continue
        # the path itself may only differ by the leading directory
        if op != f and not (f.startswith(NEW + "/") and op.startswith(OLD + "/") and f[len(NEW):] == op[len(OLD):]):
            nonmech.append(f"{f}: path differs by more than the package directory")
            continue
        new_b = (ROOT / f).read_bytes() if not (ROOT / f).is_symlink() else None
        old_b = git("cat-file", "blob", old_files[op], text=False)
        if new_b is None:
            continue
        try:
            rev = reverse(new_b.decode("utf-8")).encode("utf-8")
        except UnicodeDecodeError:
            rev = new_b
        if rev != old_b:
            nonmech.append(f"{f}: not just the rename")
        elif new_b != old_b:
            changed_files += 1
        if op != f:
            renamed += 1
    problems += nonmech[:20]
    say(not problems, f"every change vs {base} is the rename and nothing else "
        f"({changed_files} files rewritten, {renamed} files moved)")
    for p in problems:
        print("     " + p)
    for g in GENERATED:
        gen = ROOT / g
        say(gen.exists(), f"generated file present: {g}")
    r = subprocess.run([sys.executable, "scripts/ci/repo-root-classify.py", "--check"],
                       cwd=ROOT, capture_output=True, text=True)
    say(r.returncode == 0, "docs/dev/repo-root-classification.md matches its generator")
    r = subprocess.run([sys.executable, "scripts/engine-sync/manifest.py", "verify"],
                       cwd=ROOT, capture_output=True, text=True)
    say(r.returncode == 0, "engine/manifest.json matches manifest.py verify")


def check_reproduce(base: str) -> None:
    with tempfile.TemporaryDirectory(prefix="fx-rename-") as td:
        tmp = Path(td) / "base"
        subprocess.run(["git", "clone", "-q", "--no-checkout", str(ROOT), str(tmp)], check=True)
        git("checkout", "-q", base, cwd=tmp)
        for t in TOOLS:
            (tmp / t).parent.mkdir(parents=True, exist_ok=True)
            (tmp / t).write_bytes((ROOT / t).read_bytes())
            git("add", t, cwd=tmp)
        r = subprocess.run([sys.executable, "scripts/rename/rename-backend-to-fx-engine.py", "--apply"],
                           cwd=tmp, capture_output=True, text=True)
        say(r.returncode == 0, f"codemod runs on {base}: {r.stdout.strip() or r.stderr.strip()[-200:]}")
        if r.returncode != 0:
            return
        git("add", "-A", cwd=tmp)
        # compare against this checkout's working tree contents
        diffs = []
        theirs = {}
        for line in git("ls-files", "-s", "-z", cwd=tmp).split("\0"):
            if line:
                meta, path = line.split("\t", 1)
                theirs[path] = meta.split()[1]
        mine_paths = set(tracked())
        if set(theirs) != mine_paths:
            diffs.append(f"file sets differ: only here {sorted(mine_paths - set(theirs))[:3]}, "
                         f"only in codemod output {sorted(set(theirs) - mine_paths)[:3]}")
        common = [p for p in sorted(mine_paths & set(theirs)) if not (ROOT / p).is_symlink()]
        hashes = subprocess.run(["git", "hash-object", "--stdin-paths"], cwd=ROOT, input="\n".join(common) + "\n",
                                capture_output=True, text=True, check=True).stdout.split()
        for path, h in zip(common, hashes):
            if h != theirs[path]:
                diffs.append(f"{path} differs from the codemod output")
        say(not diffs, f"codemod output on {base} is identical to this tree ({len(mine_paths)} files)")
        for d in diffs[:20]:
            print("     " + d)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--base", help="the pre-rename commit to compare against")
    ap.add_argument("--all", action="store_true", help="list every residue line")
    ap.add_argument("--reproduce", action="store_true", help="also re-run the codemod on --base")
    a = ap.parse_args()
    global LIMIT
    LIMIT = 10**9 if a.all else 40
    check_layout()
    check_residue()
    check_imports()
    if a.base:
        check_mechanical(a.base)
        if a.reproduce:
            check_reproduce(a.base)
    print("RESULT: " + ("FAIL" if fails else "PASS") + f" ({fails} failing)")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
