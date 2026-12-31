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
import site
import subprocess
import tempfile

import pytest

# No test may start the installed Claude CLI: it runs on the developer's own
# login and acts in the checkout. A test once turned the pytest process itself
# into it, through an exec it did not know it could reach.
_REAL_CLAUDE = {(st.st_dev, st.st_ino) for st in
                (os.stat(found) for found in
                 (shutil.which("claude"), os.path.expanduser("~/.local/bin/claude"))
                 if found and os.path.exists(found))}

# The check below runs inside a test's own patches (os.fsdecode, os.stat,
# shutil.which, os.environ ...), so it keeps the originals from load time.
_stat, _access, _fspath, _environ = os.stat, os.access, os.fspath, os.environ
_PathLike, _X_OK, _SEP, _PATHSEP, _DEFPATH = os.PathLike, os.X_OK, os.sep, os.pathsep, os.defpath


def _is_real_claude(program, env):
    """Whether starting `program` with this environment runs the installed CLI:
    the first executable file a PATH lookup finds, compared by device and inode."""
    if isinstance(program, bytes):
        program = program.decode("utf-8", "surrogateescape")
    if _SEP in program:
        candidates = [program]
    else:
        path = (_environ if env is None else env).get("PATH")
        path = path if path is not None else _environ.get("PATH", _DEFPATH)
        candidates = [(folder or ".") + _SEP + program for folder in path.split(_PATHSEP)]
    for candidate in candidates:
        try:
            st = _stat(candidate)
        except (OSError, ValueError):
            continue
        if st.st_mode & 0o170000 != 0o040000 and _access(candidate, _X_OK):
            return (st.st_dev, st.st_ino) in _REAL_CLAUDE
    return False

# The whole run has a home of its own, so that a child script that puts
# ~/.local/bin back on PATH finds the stand-in below, not the installed claude.
os.environ.setdefault("PYTHONUSERBASE", site.getuserbase())  # pip --user packages stay importable
# It sits in the real home, not in /tmp: the safety hook lets every write under
# /tmp through, so a home there would change what the hook's tests see.
try:
    _HOME = tempfile.mkdtemp(prefix=".fx-test-home-", dir=os.path.expanduser("~"))
except OSError:  # no home to write in
    _HOME = tempfile.mkdtemp(prefix="fx-test-home-")
os.environ["HOME"] = _HOME
os.environ.pop("XDG_CONFIG_HOME", None)
# With that home git finds no login, and would open the desktop's password
# window through SSH_ASKPASS: it fails instead.
os.environ.update(GIT_TERMINAL_PROMPT="0", GIT_ASKPASS="true", SSH_ASKPASS="")
# The same for runtime state: a shell that names the real state folder would
# have the tests, and the servers they start, write to it (a budget reset among
# other things).
os.environ["AUTONOMOUS_TEAM_STATE_DIR"] = os.path.join(_HOME, "state")
os.makedirs(os.environ["AUTONOMOUS_TEAM_STATE_DIR"])
os.environ.pop("STATS_DB_PATH", None)
_STAND_IN = os.path.join(_HOME, ".local", "bin", "claude")
os.makedirs(os.path.dirname(_STAND_IN))
with open(_STAND_IN, "w", encoding="utf-8") as _f:
    _f.write("#!/bin/sh\necho 'a test tried to start claude' >&2\nexit 97\n")
os.chmod(_STAND_IN, 0o755)
with open(os.path.join(_HOME, ".gitconfig"), "w", encoding="utf-8") as _f:
    _f.write("[user]\n\tname = test\n\temail = test@example.invalid\n")


def pytest_unconfigure(config):
    shutil.rmtree(_HOME, ignore_errors=True)


@pytest.fixture(autouse=True)
def no_real_claude():
    """os.exec* fails, subprocess refuses the installed claude, and what a child
    process finds as claude is a stand-in that only fails."""
    # A patcher of its own: asking for the `monkeypatch` fixture here would set
    # it up before every test's own fixtures and so undo it after them.
    with pytest.MonkeyPatch.context() as patcher:
        _guard(patcher)
        yield


def _guard(monkeypatch):
    monkeypatch.setenv("CLAUDE_BIN", _STAND_IN)
    monkeypatch.setenv("AF_CLAUDE_BIN", _STAND_IN)
    monkeypatch.setenv("PATH", f"{os.path.dirname(_STAND_IN)}{os.pathsep}{os.environ.get('PATH', os.defpath)}")

    session = os.getpid()

    def refuse(path, *args):
        said = f"a test tried to replace itself with {path!r}"
        if os.getpid() != session:  # a fork: raising would let it carry on as a second pytest
            os.write(2, (said + "\n").encode())
            os._exit(97)
        raise AssertionError(said)
    for name in ("execv", "execve", "execvp", "execvpe"):
        monkeypatch.setattr(os, name, refuse)

    start = subprocess.Popen.__init__

    def guarded(self, args, *rest, **kwargs):
        program = kwargs.get("executable") or (args if isinstance(args, (str, _PathLike)) else args[0])
        if _is_real_claude(_fspath(program), kwargs.get("env")):
            raise AssertionError(f"a test tried to start the installed claude: {args!r}")
        start(self, args, *rest, **kwargs)
    monkeypatch.setattr(subprocess.Popen, "__init__", guarded)


def pytest_collection_modifyitems(items):
    """Every test must come from the file it is listed under, not from a same-named one."""
    for module in {item.getparent(pytest.Module) for item in items} - {None}:
        loaded = getattr(module.obj, "__file__", None)
        if loaded and os.path.realpath(loaded) != os.path.realpath(str(module.path)):
            raise pytest.UsageError(f"{module.path} ran the module of {loaded}: two files share one module name")


@pytest.hookimpl(trylast=True)
def pytest_configure(config):
    args = getattr(config, "args", None)
    if args:
        config.args = [a for a in args if not str(a).startswith("archive/")]


# The local listeners take only loopback Host names without a key, and Starlette's
# test client calls itself "testserver": give it the address a real caller uses.
try:
    from starlette.testclient import TestClient as _TestClient
except ImportError:  # the FastAPI tests skip or fail on their own
    pass
else:
    from urllib.parse import urljoin as _urljoin

    _client_init, _client_ws = _TestClient.__init__, _TestClient.websocket_connect

    def _init(self, app, base_url="http://127.0.0.1:18099", *args, **kwargs):
        _client_init(self, app, base_url, *args, **kwargs)

    def _websocket_connect(self, url, *args, **kwargs):
        return _client_ws(self, _urljoin("ws://127.0.0.1:18099", url), *args, **kwargs)

    _TestClient.__init__, _TestClient.websocket_connect = _init, _websocket_connect

