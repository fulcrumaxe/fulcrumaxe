"""Two projects with the engine on one computer must not share a name.

Each test installs the engine into scratch projects and runs the real scripts,
with tmux, gh, claude, systemctl and crontab stubbed. The names they make in
/tmp end in keys made from the scratch paths; each test removes the ones it
made. It also fails if a name every project used to share is created or written.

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
            if not k.startswith(("FX_", "AUTONOMOUS_", "GIT_", "AF_", "PYTEST_", "CLAUDE"))}
    return {**keep, "PATH": f"{bin_dir}{os.pathsep}{keep['PATH']}", "HOME": str(home),
            "PYTHONDONTWRITEBYTECODE": "1", "TMUX_LOG": str(tmp_path / "tmux.log"),
            "TMUX_SESSIONS": "", "TMUX_SESSION_PATH": "", "AUTONOMOUS_TEAM_REPO": "acme/x"}


@pytest.fixture
def made():
    """Files and folders this test itself caused; removed afterwards."""
    paths: list[str] = []
    yield paths
    for path in paths:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        elif os.path.lexists(path):
            os.unlink(path)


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


def test_case_and_slash_or_dash_give_different_keys(env, tmp_path):
    keys = [said_key(env, install(tmp_path / name)) for name in ("x/a/b", "x/a-b", "y/App", "y/app")]
    assert len({k.lower() for k in keys}) == 4, keys


@pytest.mark.parametrize("project,layout", [("one", 1), ("two", 2)])
def test_the_trigger_and_its_server_use_this_projects_fifo(env, tmp_path, project, layout):
    engine = install(tmp_path / project, layout)
    trigger, server = py(env, engine, "from fx_engine import trigger, server\n"
                                      "print(trigger.FIFO); print(server.FIFO_PATH)").splitlines()
    assert trigger == server == f"/tmp/af-trigger-{key_of(tmp_path / project)}.fifo"


def test_the_trigger_uses_an_old_fifo_only_for_its_own_projects_server(env, tmp_path):
    engine = install(tmp_path / "one")
    other = tmp_path / "other"
    other.mkdir()
    old = tmp_path / "old.fifo"
    os.mkfifo(old)
    ask = ("from fx_engine import trigger\n"
           f"trigger.OLD_FIFO = {str(old)!r}\n"
           "trigger.FIFO = '/nonexistent/new.fifo'\n"
           "print(trigger._listening_fifo())")
    reader = "import os,sys,time; os.open(sys.argv[1], os.O_RDONLY|os.O_NONBLOCK); print(1, flush=True); time.sleep(60)"
    for where, expected in ((other, "None"), (engine, str(old))):
        held = subprocess.Popen([sys.executable, "-c", reader, str(old)], cwd=where, stdout=subprocess.PIPE)
        try:
            held.stdout.readline()
            assert py(env, engine, ask).splitlines()[-1] == expected
        finally:
            held.kill()
            held.wait()


@pytest.mark.parametrize("project", ["one", "two"])
def test_each_project_gets_its_own_tmux_session_and_log(env, made, tmp_path, project):
    engine = install(tmp_path / project)
    key = key_of(engine)
    made.append(f"/tmp/af-stderr-{key}.log")
    run(env, engine, "bash", str(engine / "scripts" / "orchestrate.sh"))
    assert f"new-session -d -s af-{key} " in tmux_calls(env)
    assert f"/tmp/af-stderr-{key}.log" in tmux_calls(env)


def test_an_old_af_session_is_attached_only_by_the_project_that_started_it(env, made, tmp_path):
    engine = install(tmp_path / "one")
    key = key_of(engine)
    made.append(f"/tmp/af-stderr-{key}.log")
    script = str(engine / "scripts" / "orchestrate.sh")
    mine = run(env, engine, "bash", script, TMUX_SESSIONS="af", TMUX_SESSION_PATH=str(engine))
    assert "Scheduled runs still reach it" in mine.stdout
    assert "new-session" not in tmux_calls(env)

    theirs = run(env, engine, "bash", script, TMUX_SESSIONS="af", TMUX_SESSION_PATH=str(tmp_path))
    assert "leaving it alone" in theirs.stdout
    assert f"new-session -d -s af-{key} " in tmux_calls(env)
    assert tmux_calls(env).count("attach-session -t =af\n") == 1  # by the first run only


@pytest.mark.parametrize("project", ["one", "two"])
def test_visual_verify_kills_only_its_own_projects_session(env, made, tmp_path, project):
    engine = install(tmp_path / project)
    key = key_of(engine)
    made.append(f"/tmp/verify-checkpoints-{key}")
    checkpoints = tmp_path / "none.json"
    checkpoints.write_text('{"checkpoints": []}')
    run(env, engine, "bash", str(engine / "scripts" / "visual-verify.sh"), "true", check=False,
        CHECKPOINTS_FILE=str(checkpoints))
    assert f"kill-session -t tui-verify-{key}\n" in tmux_calls(env)
    assert "kill-session -t tui-verify\n" not in tmux_calls(env)


def test_one_projects_context_is_not_served_to_another(env, made, tmp_path):
    said = []
    for project in ("one", "two"):
        engine = install(tmp_path / project)
        made.append(f"/tmp/af-project-context-{key_of(engine)}.txt")
        (engine / "fx_engine" / "context_manager.py").write_text(f"print('context of {project}')\n")
        said.append(run(env, engine, "bash", str(engine / "scripts" / "inject-context.sh")).stdout)
    assert said == ["context of one", "context of two"]


@pytest.mark.parametrize("project,layout", [("one", 1), ("two", 2)])
def test_scheduled_job_locks_breakers_and_caches_are_the_projects_own(env, tmp_path, project, layout):
    engine = install(tmp_path / project, layout)
    key = key_of(tmp_path / project)
    breaker = py(env, engine, "from fx_engine import scheduled_jobs_status as s\nprint(s._breaker_path('j'))")
    assert breaker == f"/tmp/autonomous-sched-breaker-{key}-j.json"
    names = run(env, engine, "bash", "-c",
                # The dispatcher's own assignments, without running a tick.
                'eval "$(sed -n \'/^SCRIPT_DIR=/,/^CACHED_JOBS_FILE=/p\' "$1" | sed "s|\\${BASH_SOURCE\\[0\\]}|$1|")";'
                ' printf "%s\\n" "$LOCK_BASE" "${BREAKER_BASE:-}-j.json" "$MANIFEST_HASH_CACHE_FILE" "$CACHED_JOBS_FILE"',
                "names", str(engine / "scripts" / "schedule" / "dispatcher.sh")).stdout.split()
    assert names == [f"/tmp/autonomous-scheduled-jobs-{key}", breaker,
                     f"/tmp/autonomous-sched-manifest-cache-{key}.txt",
                     f"/tmp/autonomous-sched-jobs-cache-{key}.json"]


def test_a_watchdog_holding_its_lock_does_not_silence_another_projects(env, made, tmp_path):
    first, second = install(tmp_path / "one"), install(tmp_path / "two")
    k1, k2 = key_of(first), key_of(second)
    made.extend(f"/tmp/loop-watchdog-{k}.lock" for k in (k1, k2))
    with open(f"/tmp/loop-watchdog-{k1}.lock", "w") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        for engine, key, skipped in ((first, k1, True), (second, k2, False)):
            out = run(env, engine, "bash", str(engine / "scripts" / "loop-watchdog.sh"), "--dry-run",
                      check=False, AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / f"state-{key}"))
            assert ("another watchdog instance" in out.stdout) is skipped, out.stdout + out.stderr
            assert f"/tmp/loop-watchdog-{key}.lock" in out.stdout or not skipped
