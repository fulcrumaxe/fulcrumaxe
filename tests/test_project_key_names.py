"""Two projects with the engine on one computer must not share a name.

Each test installs the engine into scratch projects and runs the real scripts,
with tmux, gh, claude, systemctl and crontab stubbed. HOME is a scratch
folder, so runtime files stay under the test's own. A test fails if a
name every project used to share in /tmp is created or written.

The expected key is worked out here, not asked of the code under test, so the
tests also run against a tree that has no per-project names.
"""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parent.parent

# The names every project on a computer used to share.
SHARED = [f"/tmp/{name}" for name in (
    "af-trigger.fifo", "af-stderr.log", "verify-checkpoints", "af-project-context.txt",
    "autonomous-scheduled-jobs", "autonomous-sched-manifest-cache.txt",
    "autonomous-sched-jobs-cache.json", "loop-watchdog.lock", "cb-status.json",
    "health-status.json", "api-integration-test.log")]

TMUX_STUB = """#!/usr/bin/env bash
echo "$*" >> "$TMUX_LOG"
case "$1" in
  has-session) for s in $TMUX_SESSIONS; do { [ "$3" = "=$s" ] || [ "$3" = "$s" ]; } && exit 0; done; exit 1 ;;
  display-message) echo "$TMUX_SESSION_PATH" ;;
esac
exit 0
"""


def written(path: str):
    try:
        stat = os.lstat(path)
    except FileNotFoundError:
        return None
    return stat.st_ino, stat.st_mtime_ns


@pytest.fixture(autouse=True)
def no_shared_name_appears():
    before = {path: written(path) for path in SHARED}
    yield
    touched = [path for path in SHARED if written(path) != before[path]]
    assert not touched, f"written under a name every project shares: {touched}"


def git(cwd, *args):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", str(cwd), *args],
                   check=True, capture_output=True)


def install(project: Path, layout: int = 1) -> Path:
    """A project with the engine in it; returns the engine's folder."""
    engine = project / ".fulcrumaxe" / "engine" if layout == 2 else project
    engine.mkdir(parents=True)
    for folder in ("fx_engine", "scripts", "hooks"):
        shutil.copytree(ENGINE / folder, engine / folder, symlinks=True,
                        ignore=shutil.ignore_patterns("__pycache__", "tests", "test_*"))
    (project / ".autonomous-team").mkdir(exist_ok=True)
    (project / ".autonomous-team" / "project.json").write_text(
        json.dumps({"repo": f"acme/{project.name}", "state_dir": str(project.parent / f"{project.name}-state")}))
    git(project, "init", "-q")
    git(project, "add", "-A")
    git(project, "commit", "-qm", "install")
    return engine


def key_of(project: Path) -> str:
    root = os.path.realpath(project)
    label = re.sub(r"[^A-Za-z0-9]+", "-", os.path.basename(root)).strip("-")[:20] or "project"
    return f"{label}-{hashlib.sha256(os.fsencode(root)).hexdigest()[:8]}"


@pytest.fixture
def env(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    for name, body in (("tmux", TMUX_STUB), ("gh", "#!/bin/sh\nexit 1\n"), ("claude", "#!/bin/sh\nexit 1\n"),
                       ("systemctl", "#!/bin/sh\nexit 1\n"), ("crontab", "#!/bin/sh\nexit 1\n")):
        (bin_dir / name).write_text(body)
        (bin_dir / name).chmod(0o755)
    home = tmp_path / "home"
    home.mkdir()
    keep = {k: v for k, v in os.environ.items()
            if not k.startswith(("FX_", "AUTONOMOUS_", "GIT_", "AF_", "PYTEST_", "CLAUDE", "XDG_"))}
    run_user = tmp_path / "run"
    run_user.mkdir(mode=0o700)
    return {**keep, "PATH": f"{bin_dir}{os.pathsep}{keep['PATH']}", "HOME": str(home),
            "PYTHONDONTWRITEBYTECODE": "1", "XDG_RUNTIME_DIR": str(run_user), "TMUX_LOG": str(tmp_path / "tmux.log"),
            "TMUX_SESSIONS": "", "TMUX_SESSION_PATH": "", "AUTONOMOUS_TEAM_REPO": "acme/x"}


def run(env, engine: Path, *cmd, check=True, **extra):
    done = subprocess.run(cmd, cwd=engine, env={**env, **extra}, capture_output=True, text=True, timeout=120)
    if check:
        assert done.returncode == 0, done.stdout + done.stderr
    return done


def py(env, engine: Path, code: str) -> str:
    """Run *code* with the engine at *engine* importable."""
    return run(env, engine, sys.executable, "-c", code, PYTHONPATH=str(engine)).stdout.strip()


def said_key(env, engine: Path) -> str:
    return run(env, engine, sys.executable, str(engine / "fx_engine" / "project_key.py")).stdout.strip()


def folder_of(env, project: Path) -> Path:
    return Path(env["HOME"]) / ".fulcrumaxe-run" / key_of(project)


def tmux_calls(env) -> str:
    log = Path(env["TMUX_LOG"])
    return log.read_text() if log.exists() else ""


@pytest.mark.parametrize("layout", [1, 2])
def test_every_worktree_and_link_of_a_project_has_the_main_checkouts_key(env, tmp_path, layout):
    project = tmp_path / "my projects" / "App one"
    engine = install(project, layout)
    main = said_key(env, engine)
    assert main == key_of(project) and main.startswith("App-one-")

    worktree = tmp_path / "my projects" / "a work tree"
    git(project, "worktree", "add", "-q", "--detach", str(worktree))
    assert said_key(env, worktree / engine.relative_to(project)) == main

    link = tmp_path / "a link"
    link.symlink_to(project)
    assert said_key(env, link / engine.relative_to(project)) == main


@pytest.mark.parametrize("command", [[], ["root"], ["dir"]])
def test_another_engine_named_in_pythonpath_does_not_change_the_answer(env, tmp_path, command):
    mine, theirs = install(tmp_path / "one"), install(tmp_path / "two")
    script = str(mine / "fx_engine" / "project_key.py")
    clean = run(env, mine, sys.executable, script, *command).stdout
    assert run(env, mine, sys.executable, script, *command, PYTHONPATH=str(theirs)).stdout == clean
    assert key_of(mine) in clean or command == ["root"]


def test_case_and_slash_or_dash_give_different_keys(env, tmp_path):
    keys = [said_key(env, install(tmp_path / name)) for name in ("x/a/b", "x/a-b", "y/App", "y/app")]
    assert len({k.lower() for k in keys}) == 4, keys


@pytest.mark.parametrize("project,layout", [("one", 1), ("two", 2)])
def test_the_trigger_and_its_server_use_this_projects_fifo(env, tmp_path, project, layout):
    engine = install(tmp_path / project, layout)
    trigger, server = py(env, engine, "from fx_engine import trigger, server\n"
                                      "print(trigger.FIFO); print(server.FIFO_PATH)").splitlines()
    assert trigger == server == str(folder_of(env, tmp_path / project) / "trigger.fifo")


READER = ("import os,sys,time\n"
          "os.open(sys.argv[1], os.O_RDONLY|os.O_NONBLOCK)\n"
          "print(1, flush=True); time.sleep(60)")


@pytest.mark.parametrize("name,readers,expected", [
    ("pipe", ["theirs"], "None"),     # another project's TUI: a run without the TUI
    ("pipe", [], "None"),             # held by nobody
    ("file", [], "None"),
    ("link", [], "None"),
    ("pipe", ["mine"], "False"),      # our TUI from before the update: nothing beside it
    ("pipe", ["mine", "theirs"], "False"),
    ("pipe without /proc", ["mine"], "None"),
])
def test_only_this_projects_own_tui_on_the_old_fifo_skips_a_run(env, tmp_path, name, readers, expected):
    engine = install(tmp_path / "one")
    other = install(tmp_path / "two")
    old = tmp_path / "old.fifo"
    if name == "file":
        old.write_text("")
    elif name == "link":
        os.mkfifo(tmp_path / "real.fifo")
        old.symlink_to(tmp_path / "real.fifo")
    else:
        os.mkfifo(old)
    ask = ("import pathlib\nfrom fx_engine import trigger\n"
           f"trigger.OLD_FIFO = {str(old)!r}\n"
           + ("trigger.Path = lambda _: pathlib.Path('/nonexistent')\n" if "/proc" in name else "")
           + "print(trigger._listening_fifo())")
    held = []
    try:
        for reader in readers:
            held.append(subprocess.Popen([sys.executable, "-c", READER, str(old)],
                                         cwd=engine if reader == "mine" else other, stdout=subprocess.PIPE))
            held[-1].stdout.readline()
        assert py(env, engine, ask).splitlines()[-1] == expected  # None or False: never the old pipe
    finally:
        for process in held:
            process.kill()
            process.wait()


def test_a_child_that_puts_the_home_bin_first_on_path_finds_no_real_claude():
    done = subprocess.run(["bash", "-c", 'export PATH="$HOME/.local/bin:$PATH"; claude; echo "$HOME"'],
                          capture_output=True, text=True, timeout=30)
    assert "a test tried to start claude" in done.stderr and "fx-test-home-" in done.stdout


def test_the_claude_guard_leaves_monkeypatch_to_the_test(request):
    """Were the guard to request it, every test's patches would be undone after
    its other fixtures' teardown, and cleanups that run there fail."""
    assert "monkeypatch" not in request.fixturenames
    assert os.environ["CLAUDE_BIN"].startswith(os.environ["HOME"])  # the guard is on


def test_something_else_under_the_pipes_name_is_not_written_to(env, tmp_path):
    engine = install(tmp_path / "one")
    folder = folder_of(env, engine)
    folder.mkdir(parents=True, mode=0o700)
    (folder / "trigger.fifo").write_text("")
    ask = ("from fx_engine import trigger\ntrigger.OLD_FIFO = '/nonexistent'\n"
           "print(trigger._listening_fifo())")
    assert py(env, engine, ask).endswith("None")


@pytest.mark.parametrize("from_", ["python", "shell"])
def test_the_runtime_folder_is_private_and_refused_when_it_is_not_ours(env, tmp_path, from_):
    engine = install(tmp_path / "one")
    cmd = ([sys.executable, str(engine / "fx_engine" / "project_key.py"), "dir"] if from_ == "python" else
           ["bash", "-c", 'source "$1" && fx_runtime_dir', "x", str(engine / "scripts" / "lib" / "project-key.sh")])
    folder = folder_of(env, engine)
    assert run(env, engine, *cmd).stdout.strip() == str(folder)
    assert [f.stat().st_mode & 0o777 for f in (folder.parent, folder)] == [0o700, 0o700]

    folder.chmod(0o755)  # readable by others: closed again
    run(env, engine, *cmd)
    assert folder.stat().st_mode & 0o777 == 0o700

    for spoil in ("others may write", "a link", "a file"):
        shutil.rmtree(folder, ignore_errors=True)
        if folder.is_symlink() or folder.is_file():
            folder.unlink()
        if spoil == "others may write":
            folder.mkdir()
            folder.chmod(0o770)
        elif spoil == "a link":
            folder.symlink_to(tmp_path)
        else:
            folder.write_text("")
        done = run(env, engine, *cmd, check=False)
        assert done.returncode != 0 and "nothing is put there" in done.stderr and not done.stdout, spoil


def test_the_runtime_folder_is_the_same_with_and_without_xdg_runtime_dir(env, tmp_path):
    engine = install(tmp_path / "one")
    ask = "from fx_engine import project_key as k\nprint(k.runtime_path('x'))"
    without = {k: v for k, v in env.items() if k != "XDG_RUNTIME_DIR"}
    lib = str(engine / "scripts" / "lib" / "project-key.sh")
    for where in (env, without):
        assert py(where, engine, ask) == str(folder_of(env, engine) / "x")
        shell = run(where, engine, "bash", "-c", 'source "$1" && fx_runtime_dir', "x", lib)
        assert shell.stdout.strip() == str(folder_of(env, engine))


def test_another_users_runtime_folder_is_refused(env, tmp_path):
    engine = install(tmp_path / "one")
    said = py(env, engine, "import os\nfrom fx_engine import project_key as k\n"
                           "k.runtime_dir()\nreal = os.getuid()\nos.getuid = lambda: real + 1\n"
                           "try:\n    k._own_folder(os.path.expanduser('~/.fulcrumaxe-run'))\n"
                           "except k.RuntimeDirError as e:\n    print(e)")
    assert "not a folder of yours" in said


def test_a_pipe_nobody_reads_is_not_waited_on(env, tmp_path):
    engine = install(tmp_path / "one")
    os.mkfifo(tmp_path / "left.fifo")
    said = py(env, engine, "import errno\nfrom fx_engine import trigger\n"
                           f"try:\n    open({str(tmp_path / 'left.fifo')!r}, 'w', opener=trigger._open_if_read)\n"
                           "except OSError as e:\n    print(errno.errorcode[e.errno])")
    assert said.endswith("ENXIO")


@pytest.mark.parametrize("project", ["one", "two"])
def test_each_project_gets_its_own_tmux_session_and_log(env, tmp_path, project):
    engine = install(tmp_path / project)
    key = key_of(engine)
    run(env, engine, "bash", str(engine / "scripts" / "orchestrate.sh"))
    assert f"new-session -d -s af-{key} " in tmux_calls(env)
    assert str(folder_of(env, engine) / "stderr.log") in tmux_calls(env)


def test_an_old_af_session_is_attached_only_by_the_project_that_started_it(env, tmp_path):
    engine = install(tmp_path / "one")
    key = key_of(engine)
    script = str(engine / "scripts" / "orchestrate.sh")
    mine = run(env, engine, "bash", script, TMUX_SESSIONS="af", TMUX_SESSION_PATH=str(engine))
    assert "Scheduled runs still reach it" in mine.stdout
    assert "new-session" not in tmux_calls(env)

    theirs = run(env, engine, "bash", script, TMUX_SESSIONS="af", TMUX_SESSION_PATH=str(tmp_path))
    assert "leaving it alone" in theirs.stdout
    assert f"new-session -d -s af-{key} " in tmux_calls(env)
    assert tmux_calls(env).count("attach-session -t =af\n") == 1  # by the first run only


@pytest.mark.parametrize("project", ["one", "two"])
def test_visual_verify_kills_only_its_own_projects_session(env, tmp_path, project):
    engine = install(tmp_path / project)
    key = key_of(engine)
    checkpoints = tmp_path / "none.json"
    checkpoints.write_text('{"checkpoints": []}')
    run(env, engine, "bash", str(engine / "scripts" / "visual-verify.sh"), "true", check=False,
        CHECKPOINTS_FILE=str(checkpoints))
    assert f"kill-session -t tui-verify-{key}\n" in tmux_calls(env)
    assert "kill-session -t tui-verify\n" not in tmux_calls(env)


def test_one_projects_context_is_not_served_to_another(env, tmp_path):
    said = []
    for project in ("one", "two"):
        engine = install(tmp_path / project)
        (engine / "fx_engine" / "context_manager.py").write_text(f"print('context of {project}')\n")
        said.append(run(env, engine, "bash", str(engine / "scripts" / "inject-context.sh")).stdout)
    assert said == ["context of one", "context of two"]


@pytest.mark.parametrize("project,layout", [("one", 1), ("two", 2)])
def test_scheduled_job_locks_breakers_and_caches_are_the_projects_own(env, tmp_path, project, layout):
    engine = install(tmp_path / project, layout)
    breaker = py(env, engine, "from fx_engine import scheduled_jobs_status as s\nprint(s._breaker_path('j'))")
    folder = folder_of(env, tmp_path / project)
    assert breaker == str(folder / "breaker-j.json")
    names = run(env, engine, "bash", "-c",
                # The dispatcher's own assignments, without running a tick.
                'eval "$(sed -n \'/^SCRIPT_DIR=/,/^CACHED_JOBS_FILE=/p\' "$1" | sed "s|\\${BASH_SOURCE\\[0\\]}|$1|")";'
                ' printf "%s\\n" "$LOCK_BASE" "${BREAKER_BASE:-}-j.json" "$MANIFEST_HASH_CACHE_FILE" "$CACHED_JOBS_FILE"',
                "names", str(engine / "scripts" / "schedule" / "dispatcher.sh")).stdout.split()
    assert names == [str(folder / "locks"), str(folder / "breaker-j.json"),
                     str(folder / "manifest-cache.txt"), str(folder / "jobs-cache.json")]


def test_a_watchdog_holding_its_lock_does_not_silence_another_projects(env, tmp_path):
    first, second = install(tmp_path / "one"), install(tmp_path / "two")
    folder = folder_of(env, first)
    folder.mkdir(parents=True, mode=0o700)
    with open(folder / "loop-watchdog.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        for engine, skipped in ((first, True), (second, False)):
            out = run(env, engine, "bash", str(engine / "scripts" / "loop-watchdog.sh"), "--dry-run",
                      check=False, AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / f"state-{engine.name}"))
            assert ("another watchdog instance" in out.stdout) is skipped, out.stdout + out.stderr
