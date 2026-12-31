"""With no person at the terminal, a missing login is an error and never a
prompt; and a gh call that hangs does not hold the CI gate.

The remote is a local server that asks for a login. The askpass stand-ins only
note that they were called, so a failure here opens no window.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

ENGINE = Path(__file__).resolve().parents[1]


@pytest.fixture
def locked_remote():
    asked: list[str] = []

    class Locked(BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            asked.append(self.path)
            self.send_response(401)
            self.send_header("WWW-Authenticate", 'Basic realm="invented"')
            self.end_headers()

        def log_message(self, *args):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Locked)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield f"http://127.0.0.1:{server.server_port}/invented.git", asked
    server.shutdown()


def _script(path: Path, text: str) -> str:
    path.parent.mkdir(exist_ok=True)
    path.write_text("#!/bin/sh\n" + text)
    path.chmod(0o755)
    return str(path)


def _bare_env(tmp_path: Path) -> tuple[dict, Path]:
    """An empty HOME, none of the no-prompt settings, and askpass stand-ins."""
    called = tmp_path / "called"
    ask = _script(tmp_path / "bin" / "askpass", f'echo "$1" >> {called}\n')
    _script(tmp_path / "bin" / "gh", "exit 1\n")
    (tmp_path / "home").mkdir(exist_ok=True)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("GIT_", "SSH_", "FX_"))}
    env.pop("CLAUDE_PROJECT_DIR", None)
    env.update(HOME=str(tmp_path / "home"), XDG_CONFIG_HOME=str(tmp_path / "home"),
               PATH=f"{tmp_path / 'bin'}{os.pathsep}{env['PATH']}",
               # GIT_ASKPASS comes before every other askpass git knows.
               GIT_ASKPASS=ask, SSH_ASKPASS=ask,
               AUTONOMOUS_TEAM_REPO="example/project",
               AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"))
    return env, called


def _git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@example.invalid",
                    *args], check=True, capture_output=True)


def _project(tmp_path: Path, url: str) -> Path:
    project = tmp_path / "project"
    skip = shutil.ignore_patterns("__pycache__", "tests")
    for folder in ("scripts", "fx_engine"):
        shutil.copytree(ENGINE / folder, project / folder, ignore=skip)
    _git(project, "init", "-q", "-b", "main")
    _git(project, "add", "-A")
    _git(project, "commit", "-q", "-m", "invented")
    _git(project, "remote", "add", "origin", url)
    return project


def test_the_merge_hook_never_asks_for_a_login(tmp_path, locked_remote):
    url, asked = locked_remote
    project = _project(tmp_path, url)
    env, called = _bare_env(tmp_path)
    env.update(PR_PLANE_RESOLVE_OVERRIDE_NAME="code",
               PR_PLANE_RESOLVE_OVERRIDE_REPO="example/project",
               HOOK_EVENT_DIR=str(tmp_path / "events"))
    done = subprocess.run(
        ["bash", str(project / "scripts" / "post-merge-hook.sh"), "--pr", "1", "--plane", "code"],
        cwd=project, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90)
    assert asked, done.stdout + done.stderr  # the pull step did reach the remote
    assert not called.exists(), called.read_text()


@pytest.mark.parametrize("loaded", ["scripts/lib/repo-resolve.sh", "scripts/lib/code-plane-pr.sh"])
def test_loading_the_shared_libs_without_a_terminal_turns_prompts_off(tmp_path, loaded):
    env, _ = _bare_env(tmp_path)
    done = subprocess.run(
        ["bash", "-c", f'source "{ENGINE / loaded}" >/dev/null 2>&1; '
                       'echo "$GIT_TERMINAL_PROMPT $GIT_ASKPASS [$SSH_ASKPASS]"'],
        env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=30)
    assert done.stdout.strip() == "0 true []"


def test_at_a_terminal_the_prompts_stay(tmp_path):
    env, _ = _bare_env(tmp_path)
    person, terminal = os.openpty()
    try:
        done = subprocess.run(
            ["bash", "-c", f'source "{ENGINE / "scripts/lib/no-prompt.sh"}"; '
                           'echo "${GIT_TERMINAL_PROMPT-unset} $SSH_ASKPASS"'],
            env=env, stdin=terminal, capture_output=True, text=True, timeout=30)
    finally:
        os.close(person)
        os.close(terminal)
    assert done.stdout.split() == ["unset", env["SSH_ASKPASS"]]


@pytest.mark.parametrize("call", ['_ci_kill_switch_state example/project',
                                  '_ci_fetch_head_sha 1 example/project',
                                  '_ci_fetch_check_runs_json 1 example/project abc'])
def test_a_gh_call_that_hangs_is_ended(tmp_path, call):
    env, _ = _bare_env(tmp_path)
    _script(tmp_path / "bin" / "gh", "exec sleep 30\n")
    env["CI_GH_TIMEOUT_SECONDS"] = "1"
    env.pop("CI_STATUS_TEST_MODE", None)
    started = time.monotonic()
    done = subprocess.run(
        ["bash", "-c", f'source "{ENGINE / "scripts/lib/ci-status-check.sh"}"; {call}'],
        env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=25)
    assert time.monotonic() - started < 15
    assert done.stdout.strip() in ("", "unknown")  # a failed read, never a pass
