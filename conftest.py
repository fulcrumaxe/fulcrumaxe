# conftest.py (repo root) — keep archive/ out of diff-aware test selection.
#
# scripts/preflight-fast.sh runs pytest-picked (--picked --mode=branch) to
# select only tests touched by the current diff. pytest-picked's selection
# is a plain `git diff --name-status` against main, so any file moved via
# `git mv` — including into archive/ under the Archive Protocol (see
# CLAUDE.md) — shows up as "changed" and gets passed to pytest as an
# explicit collection target. pytest has no config-level way to override an
# explicitly-named collection target (`--ignore`, `--ignore-glob`, and a
# conftest's `collect_ignore*` all apply only to directory-walk discovery,
# not explicit args), so a large archival PR — this repo's own D#1890 being
# the first to hit it, moving 400+ files including several test files with
# now-broken relative sibling imports scoped to their old location — makes
# preflight-fast.sh red for a reason that has nothing to do with whether the
# diff is correct.
#
# Filtering config.args post-hoc, after pytest-picked's own pytest_configure
# has populated it (hence trylast=True — plugins are expected to run before
# conftest.py hooks of the same name, but trylast makes the ordering
# explicit rather than relying on default registration order), is the one
# hook that actually works for an explicitly-named path. Only touches
# archive/-prefixed entries; every other picked/testmon/normal pytest
# invocation is unaffected.
import os
import shutil
import subprocess

import pytest

# No test may start the installed Claude CLI: it runs on the developer's own
# login and acts in the checkout. A test once turned the pytest process itself
# into it, through an exec it did not know it could reach.
_REAL_CLAUDE = {os.path.realpath(found) for found in
                (shutil.which("claude"), os.path.expanduser("~/.local/bin/claude"))
                if found and os.path.exists(found)}


@pytest.fixture(autouse=True)
def no_real_claude(monkeypatch, tmp_path_factory):
    """os.exec* fails, subprocess refuses the installed claude, and what a child
    process finds as claude is a stand-in that only fails."""
    stand_in = tmp_path_factory.getbasetemp() / "no-claude" / "claude"
    if not stand_in.exists():
        stand_in.parent.mkdir(exist_ok=True)
        stand_in.write_text("#!/bin/sh\necho 'a test tried to start claude' >&2\nexit 97\n")
        stand_in.chmod(0o755)
    monkeypatch.setenv("CLAUDE_BIN", str(stand_in))
    monkeypatch.setenv("AF_CLAUDE_BIN", str(stand_in))
    monkeypatch.setenv("PATH", f"{stand_in.parent}{os.pathsep}{os.environ.get('PATH', os.defpath)}")

    def refuse(path, *args):
        raise AssertionError(f"a test tried to replace itself with {path!r}")
    for name in ("execv", "execve", "execvp", "execvpe"):
        monkeypatch.setattr(os, name, refuse)

    start = subprocess.Popen.__init__

    def guarded(self, args, *rest, **kwargs):
        program = kwargs.get("executable") or (args if isinstance(args, (str, os.PathLike)) else args[0])
        env = kwargs.get("env")
        found = shutil.which(os.fspath(program), path=(os.environ if env is None else env).get("PATH"))
        if found and os.path.realpath(found) in _REAL_CLAUDE:
            raise AssertionError(f"a test tried to start the installed claude: {args!r}")
        start(self, args, *rest, **kwargs)
    monkeypatch.setattr(subprocess.Popen, "__init__", guarded)


@pytest.hookimpl(trylast=True)
def pytest_configure(config):
    args = getattr(config, "args", None)
    if args:
        config.args = [a for a in args if not str(a).startswith("archive/")]
