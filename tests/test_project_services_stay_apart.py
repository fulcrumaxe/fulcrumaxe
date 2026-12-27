"""One project's timer, cron check and process stops never touch another's.

Everything runs in scratch folders with their own HOME; systemctl and crontab are stubs.
"""
from __future__ import annotations

import os
import re
import shutil
import signal
import socket
import subprocess
import time
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
NAMES = "loop-snapshot-refresh"


def git(cwd: Path, *args: str) -> None:
    # No global config (a signing prompt would wait for ever) and a limit of its own.
    subprocess.run(["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args],
                   check=True, capture_output=True, timeout=60,
                   env={**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def make(base: Path, name: str, layout: int) -> tuple[Path, Path]:
    """A scratch project; returns (project folder, engine folder)."""
    project = base / name
    engine = project if layout == 1 else project / ".fulcrumaxe" / "engine"
    for part in ("fx_engine", "scripts", "hooks"):
        shutil.copytree(REPO / part, engine / part, ignore=shutil.ignore_patterns("__pycache__", "tests"))
    state = base / f"state-{name}"
    state.mkdir()
    (state / "owner-project").write_text(f"{os.path.realpath(project)}\n")
    if layout == 2:
        settings = project / ".autonomous-team" / "project.json"
        settings.parent.mkdir()
        settings.write_text(f'{{"state_dir": "{state}"}}\n')
    git(project, "init", "-q")
    git(project, "add", "-A")
    git(project, "commit", "-qm", "start")
    return project, engine


@pytest.fixture
def world(tmp_path):
    stubs = tmp_path / "stubs"
    stubs.mkdir()
    log = tmp_path / "calls"
    cron = tmp_path / "crontab-lines"
    for tool, body in (("systemctl", f'echo "$@" >> "{log}"'), ("crontab", f'cat "{cron}" 2>/dev/null')):
        (stubs / tool).write_text(f"#!/usr/bin/env bash\n{body}\n")
        (stubs / tool).chmod(0o755)
    home = tmp_path / "home"
    home.mkdir()
    env = {k: v for k, v in os.environ.items()
           if not k.startswith(("GIT_", "XDG_", "AUTONOMOUS_", "PYTEST_"))}
    env.update(HOME=str(home), PATH=f"{stubs}{os.pathsep}{env['PATH']}")

    class World:
        base = tmp_path
        units = home / ".config" / "systemd" / "user"

        def project(self, name, layout):
            project, engine = make(tmp_path, name, layout)
            self.state_env = {} if layout == 2 else {"AUTONOMOUS_TEAM_STATE_DIR": str(tmp_path / f"state-{name}")}
            return Project(project, engine, self.state_env)

        def run(self, command, extra=None, cwd=None):
            return subprocess.run(command, env={**env, **(extra or {})}, cwd=cwd or tmp_path,
                                  capture_output=True, text=True, timeout=60)

        def calls(self):
            return log.read_text() if log.exists() else ""

        def installed(self):
            return {p.name: p.read_text() for p in self.units.glob("*")} if self.units.exists() else {}

    class Project:
        def __init__(self, root, engine, extra):
            self.root, self.engine, self.extra = root, engine, extra

        def timer(self, *args):
            done = w.run(["bash", str(self.engine / "scripts" / "install-snapshot-timer.sh"), *args], self.extra)
            assert done.returncode == 0, done.stderr
            return done.stdout

        def name(self):
            done = w.run(["python3", str(self.engine / "fx_engine" / "snapshot_timer.py"), "name"], self.extra)
            assert done.returncode == 0, done.stderr
            return done.stdout.strip()

    w = World()
    return w


@pytest.mark.parametrize("layouts", [(1, 2), (2, 1)])
def test_each_project_installs_and_removes_only_its_own_timer(world, layouts):
    a, b = world.project("alpha", layouts[0]), world.project("beta", layouts[1])
    a.timer()
    first = world.installed()
    b.timer()
    both = world.installed()
    assert {k: both[k] for k in first} == first
    assert len(both) == 4 and a.name() != b.name()
    assert str(a.engine / "scripts" / "refresh-loop-snapshot.sh") in both[f"{a.name()}.service"]
    b.timer("--uninstall")
    assert world.installed() == first
    assert f"disable --now {a.name()}.timer" not in world.calls()


@pytest.mark.parametrize("name, path_tail", [
    ("x\nExecStartPre=true", ""), ("x\ry", ""), ("x\ty", ""), ("alpha", ":/x\nExecStartPre=true")])
def test_a_control_character_in_a_folder_name_or_path_gets_no_unit(world, name, path_tail):
    a = world.project(name, 1)
    path = f"{world.base / 'stubs'}{os.pathsep}{os.environ['PATH']}{path_tail}"
    done = world.run(["bash", str(a.engine / "scripts" / "install-snapshot-timer.sh")], {**a.extra, "PATH": path})
    assert done.returncode != 0 and "control character" in done.stderr, done.stdout + done.stderr
    assert not world.installed() and "enable" not in world.calls()


def test_a_dollar_in_a_folder_name_is_not_expanded(world):
    a = world.project("pay$HOME", 1)
    a.timer()
    line = next(x for x in world.installed()[f"{a.name()}.service"].splitlines() if x.startswith("ExecStart="))
    assert "pay$$HOME/scripts/refresh-loop-snapshot.sh" in line


def test_install_does_not_write_through_a_link_at_its_own_name(world):
    a = world.project("alpha", 1)
    kept = world.base / "someones-file"
    kept.write_text("keep me\n")
    world.units.mkdir(parents=True)
    unit = world.units / f"{a.name()}.service"
    unit.symlink_to(kept)
    a.timer()
    assert kept.read_text() == "keep me\n"
    assert not unit.is_symlink() and "fx-project=" in unit.read_text()


def old_unit(world, script):
    world.units.mkdir(parents=True, exist_ok=True)
    (world.units / f"{NAMES}.service").write_text(f"[Service]\nExecStart=/usr/bin/env bash {script}\n")
    (world.units / f"{NAMES}.timer").write_text("[Timer]\n")


def test_the_old_shared_timer_is_taken_over_only_by_the_project_it_runs(world):
    a, b = world.project("alpha", 1), world.project("alpha-2", 1)
    old_unit(world, a.engine / "scripts" / "refresh-loop-snapshot.sh")
    b.timer()
    assert f"{NAMES}.service" in world.installed()
    a.timer()
    assert f"{NAMES}.service" not in world.installed()
    assert f"{a.name()}.service" in world.installed()


def test_a_timer_nothing_can_place_is_left_with_one_sentence(world):
    a = world.project("alpha", 2)
    old_unit(world, "/nowhere/gone/scripts/refresh-loop-snapshot.sh")
    said = a.timer()
    assert f"left {NAMES}.timer alone" in said
    assert f"{NAMES}.service" in world.installed()


def test_another_projects_old_timer_is_left_without_a_word(world):
    a, b = world.project("alpha", 1), world.project("beta", 1)
    old_unit(world, b.engine / "scripts" / "refresh-loop-snapshot.sh")
    said = a.timer()
    assert f"{NAMES}.timer" not in said
    assert f"{NAMES}.service" in world.installed()


def test_every_command_the_start_of_day_prints_is_there_in_an_installed_project(world):
    engine = world.project("alpha", 2).engine
    printed = [line for line in (engine / "scripts" / "start-the-day.sh").read_text().splitlines()
               if line.lstrip().startswith(("echo ", "printf "))]
    named = [path for line in printed for path in re.findall(r"""\bbash (?:\\")?([^\s'"\\);]+)""", line)]
    assert len(named) >= 7, named
    # quoted, so a folder with a space in its name can be pasted
    assert not [line for line in printed if re.search(r"\bbash \$SCRIPT_DIR", line)]
    missing = [path for path in named
               if not path.startswith("$SCRIPT_DIR/") or not Path(path.replace("$SCRIPT_DIR", str(engine / "scripts"))).is_file()]
    assert not missing, missing


def test_a_moved_project_replaces_its_old_timer_only_once_the_state_folder_says_so(world):
    a = world.project("alpha", 1)
    a.timer()
    before = a.name()
    moved = world.base / "moved"
    a.root.rename(moved)
    a.root = a.engine = moved
    state = world.base / "state-alpha"
    said = a.timer()  # the folder still records the old path: nothing proves the unit is ours
    assert f"left {before}.timer alone" in said
    (state / "owner-project").write_text(f"{os.path.realpath(moved)}\n")
    a.timer()
    assert f"{before}.service" not in world.installed()
    assert f"{a.name()}.service" in world.installed()


def test_start_the_day_judges_only_this_projects_cron_lines(world):
    """The very filter start-the-day.sh uses, fed another project's line and then our own."""
    line = next(x for x in (REPO / "scripts" / "start-the-day.sh").read_text().splitlines()
                if x.startswith("CRON_ACTIVE="))
    mine, theirs = world.base / "proj", world.base / "proj-2"
    for cron, found in ((f"* * * * * bash {theirs}/scripts/loop-watchdog.sh", ""),
                        (f"* * * * * cd {theirs} && bash scripts/loop-watchdog.sh", ""),
                        (f"* * * * * bash {mine}/scripts/loop-watchdog.sh", "loop-watchdog"),
                        (f"* * * * * cd {mine} && bash scripts/loop-watchdog.sh", "loop-watchdog")):
        (world.base / "crontab-lines").write_text(cron + "\n")
        done = world.run(["bash", "-c", f'REPO_ROOT="{mine}"; PROJECT_ROOT="{mine}"; {line}\nprintf %s "$CRON_ACTIVE"'])
        assert (found in done.stdout) if found else done.stdout == "", cron


def alive(process):
    return process.poll() is None


@pytest.fixture
def started():
    """Processes a test started itself, stopped by their handle afterwards."""
    processes = []
    yield processes
    for process in processes:
        if alive(process):
            process.send_signal(signal.SIGKILL)
        process.wait(timeout=10)


@pytest.mark.parametrize("record, stopped", [
    ("own", True), ("bare-pid", False), ("other-start", False), ("none", False),
])
def test_only_a_recorded_process_with_the_same_start_time_is_stopped(world, started, record, stopped):
    victim = subprocess.Popen(["sleep", "60"])
    started.append(victim)
    pidfile = world.base / "x.pid"
    library = REPO / "scripts" / "lib" / "recorded-process.sh"
    if record == "own":
        world.run(["bash", "-c", f'source "{library}"; fx_record_process "{pidfile}" {victim.pid}'])
    elif record != "none":
        pidfile.write_text(f"{victim.pid}\n" if record == "bare-pid" else f"{victim.pid} 1\n")
    done = world.run(["bash", "-c", f'set -euo pipefail; source "{library}"; fx_stop_recorded "{pidfile}"'])
    assert done.returncode == 0, done.stderr
    time.sleep(0.2)
    assert alive(victim) is not stopped


@pytest.mark.parametrize("script", ["cutover-dashboard.sh", "rollback-cutover.sh"])
def test_a_stranger_on_the_port_is_left_running(world, started, script):
    project = world.project("alpha", 1)
    with socket.socket() as holder:
        holder.bind(("127.0.0.1", 0))
        holder.listen()
        port = holder.getsockname()[1]
    server = subprocess.Popen(["python3", "-m", "http.server", str(port), "--bind", "127.0.0.1"],
                              cwd=world.base, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    started.append(server)
    for _ in range(100):
        with socket.socket() as probe:
            if probe.connect_ex(("127.0.0.1", port)) == 0:
                break
        time.sleep(0.1)
    done = world.run(["bash", str(project.engine / "scripts" / script)],
                     {**project.extra, "AF_ASGI_PORT": str(port), "AF_CUTOVER_TIMEOUT": "3"})
    assert alive(server)
    assert f"port {port} is in use" in done.stderr
    assert (done.returncode != 0) == (script == "cutover-dashboard.sh")
