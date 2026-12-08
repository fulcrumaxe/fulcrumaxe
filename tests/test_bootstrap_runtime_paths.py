"""Installed code must not read a repo-root directory the install does not copy.

A cloud-installed engine could not emit any events: scripts/lib/engine_emit.py
opens schemas/engine-events.v1.json, and loop-bootstrap/bootstrap-paths.generated
(what bootstrap.sh installs from when open-source/ is absent) had no schemas/.

This test finds repo-root-relative references in the code that ships (fx_engine/,
scripts/, hooks/) and fails when one names a top-level directory that is neither
installed (covered by the generated BOOTSTRAP_PATHS) nor listed below as dev-only.
A new top-level directory also fails until it is classified one way or the other.
"""
import os
import re
import subprocess

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
GENERATED = os.path.join(ROOT, "loop-bootstrap", "bootstrap-paths.generated")
BOOTSTRAP_SH = os.path.join(ROOT, "loop-bootstrap", "bootstrap.sh")
SHIPPED_TREES = ("fx_engine", "scripts", "hooks")

# Top-level directories that are deliberately not installed. Each is read only by
# maintainer/dev tooling, by the engine's own CI, or is written to rather than read.
DEV_ONLY = {
    "agents": "generated mirror of .claude/agents, installed from the .claude/ source path",
    "commands": "generated mirror of .claude/commands, installed from the .claude/ source path",
    "dashboard": "Vite frontend; scripts that touch it are dev launchers (start-dashboard has its own install)",
    "tui": "terminal UI source; referenced by dev checklists only",
    "ts-backend": "TypeScript backend; only audited by maintainer scripts",
    "engine": "the installed engine's own destination name in layout 2 (.fulcrumaxe/engine), not a source dir",
    "loop-bootstrap": "the installer itself; doctor/uninstall/seed tools run from an engine clone",
    "open-source": "export tooling; absent from installs by design",
    "docs": "documentation; referenced by drift/rename checks run from a clone",
    "wiki": "maintainer scripts read it but exit 0 when it is absent; the engine itself writes there",
    "tests": "the engine's own tests; test runners only run from a clone",
    "testsupport": "test helpers",
}


def covered_roots():
    roots = set()
    with open(GENERATED) as f:
        for line in f:
            line = line.strip()
            if line == "===":
                break
            top = line.split("/", 1)[0]
            if top and not top.startswith("."):
                roots.add(top)
    return roots


def top_level_dirs():
    out = subprocess.check_output(["git", "-C", ROOT, "ls-files"], text=True).split("\n")
    return {p.split("/", 1)[0] for p in out if "/" in p and not p.startswith(".")}


def shipped_files():
    out = subprocess.check_output(["git", "-C", ROOT, "ls-files", *SHIPPED_TREES], text=True).split("\n")
    for p in out:
        base = os.path.basename(p)
        if not p.endswith((".py", ".sh")) or base.startswith("test_") or "/tests/" in p or p.startswith("scripts/ci/"):
            continue
        yield p


def references(roots, files):
    alt = "|".join(re.escape(r) for r in sorted(roots))
    pats = [
        re.compile(r"""(?<![\w./-])["'](%s)/""" % alt),                     # "schemas/x.json"
        re.compile(r"""/\s*["'](%s)["']\s*(?:/|\))""" % alt),              # Path(...) / "schemas" / "x"
        re.compile(r"""[,(]\s*["'](%s)["']\s*,""" % alt),                   # os.path.join(root, "schemas", ...)
        re.compile(r"""\$\{?\w+\}?/(%s)/""" % alt),                         # $REPO_ROOT/schemas/x
    ]
    hits = {}
    for p in files:
        with open(os.path.join(ROOT, p), errors="replace") as f:
            for n, line in enumerate(f, 1):
                if line.lstrip().startswith("#"):
                    continue
                for pat in pats:
                    m = pat.search(line)
                    if m:
                        hits.setdefault(m.group(1), []).append("%s:%d" % (p, n))
    return hits


def test_every_top_level_dir_is_installed_or_dev_only():
    covered = covered_roots()
    unclassified = top_level_dirs() - covered - set(DEV_ONLY) - set(SHIPPED_TREES)
    assert not unclassified, "classify as installed (generated paths) or DEV_ONLY: %s" % sorted(unclassified)
    stale = set(DEV_ONLY) & covered
    assert not stale, "listed as dev-only but installed: %s" % sorted(stale)


def test_runtime_references_are_installed():
    covered = covered_roots() | set(SHIPPED_TREES)
    candidates = top_level_dirs() - set(DEV_ONLY) - set(SHIPPED_TREES)
    hits = references(candidates, shipped_files())
    missing = {r: h[:3] for r, h in hits.items() if r not in covered}
    assert not missing, "installed code reads a directory the install does not copy: %s" % missing


def test_scan_sees_the_schemas_reference():
    # Guards the scanner itself: if it stops finding the known read, the test above proves nothing.
    hits = references({"schemas"}, shipped_files())
    assert any(h.startswith("scripts/lib/engine_emit.py") for h in hits.get("schemas", [])), hits


def test_vendored_stamps_and_fixtures_are_not_installed():
    # The stamps name the private source repo and cloud paths; the fixtures are read only by the
    # sync script and tests/. Both stay out of an adopter's install.
    with open(GENERATED) as f:
        text = f.read()
    excludes = text.split("===", 1)[1].split()
    assert "*.stamp" in excludes
    assert "/app-manifest/fixtures/" in excludes


def test_layout2_destination_includes_schemas():
    # layout 2 installs under ENGINE_REL; scripts/lib/../../schemas must land beside scripts/.
    with open(BOOTSTRAP_SH) as f:
        text = f.read()
    m = re.search(r"fx_dest\(\) \{.*?^\}", text, re.S | re.M)
    assert m and "schemas|schemas/*" in m.group(0)
