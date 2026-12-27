"""The engine's own local logs hold command text, not the secrets in it.

Every value here is made up and put together from parts, so that no scanner
takes this file for a leak.

Run with:
    AUTONOMOUS_TEAM_STATE_DIR="$(mktemp -d)" python3 -m pytest tests/test_local_logs_hold_no_secrets.py -q
"""

from __future__ import annotations

import io
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

_REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_REPO))

VALUE = "Zq8x" + "7Lm2Kp9Wd4Rt6Yb1"
GITHUB = "gh" + "p_" + "A1b2C3d4E5f6G7h8I9j0K1l2"

# (command, the part of it that must not reach a log)
_SHAPES = {
    "my-token": (f"MY_TOKEN={VALUE} make", VALUE),
    "aws": (f"AWS_SECRET_ACCESS_KEY={VALUE} aws s3 ls", VALUE),
    "db-password": (f"export DB_PASSWORD='{VALUE}'", VALUE),
    "database-address": (f"psql postgres://app:{VALUE}@db.example.com/x", VALUE),
    "bare-github-token": (f"echo {GITHUB}", GITHUB),
    "token-in-address": (f"git clone https://x-access-token:{GITHUB}@github.com/o/r", GITHUB),
    "bearer": (f"curl -H 'Authorization: Bearer {VALUE}' https://example.com", VALUE),
    "curl-user": (f"curl -u admin:{VALUE} https://example.com", VALUE),
    "option": (f"tool --password {VALUE} --verbose", VALUE),
    "json": (f"curl -d '{{\"password\":\"{VALUE}\"}}' https://example.com", VALUE),
    "escaped-json": (f'curl -d "{{\\"api_key\\": \\"{VALUE}\\"}}" u', VALUE),
    "tool-input-as-text": (str({"command": f"SECRET={VALUE}\nls"}), VALUE),
    "private-key": ("cat <<EOF\n-----BEGIN " + f"PRIVATE KEY-----\n{VALUE}\nEOF", VALUE),
}

_UNCHANGED = [
    "git commit -m 'fix token refresh'",
    "GH_TOKEN=$GH_TOKEN gh pr list",
    "TOKEN=$(gh auth token) make",
    "max_tokens=4000 OLDPWD=/a PWD=/b",
    "grep -rn 'password' src",
    "docker login --password-stdin",
    "curl http://localhost:8080/a@b",
]


@pytest.mark.parametrize("command,secret", _SHAPES.values(), ids=_SHAPES.keys())
def test_the_filter_masks_the_value_and_keeps_the_command(command, secret):
    from hooks.secret_filter import clean

    out = clean(command)
    assert secret not in out
    assert "REDACTED" in out
    assert out[:4] == command[:4]


@pytest.mark.parametrize("command", _UNCHANGED)
def test_the_filter_leaves_ordinary_commands_alone(command):
    from hooks.secret_filter import clean

    assert clean(command) == command


def _rows(folder: Path) -> str:
    return "".join(p.read_text() for p in sorted(folder.glob("*.jsonl")))


def _long(limit: int) -> str:
    """A command whose secret starts just before the cut."""
    start = "true " + "a" * (limit - 30) + " "
    return start + f"echo {GITHUB}"


_SECRET_COMMAND = f"MY_TOKEN={VALUE} echo {GITHUB}"


@pytest.fixture
def sandbox(tmp_path, monkeypatch):
    import hooks.sandbox as module

    monkeypatch.setattr(module, "_TELEMETRY_DIR", tmp_path / "events")
    monkeypatch.setattr(module, "_ALLOW_SAMPLE_RATE", 1.0)
    (tmp_path / "state").mkdir()
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path / "state"))
    return module


def _writers(module, command):
    """Every writer in hooks/sandbox.py that records text from the caller."""
    decision = module.Decision(allow=False, reason=f"refused: {command}")
    return {
        "decision": lambda: module._write_telemetry("Bash", decision, "/c", command, None),
        "claude-spawn": lambda: module._write_claude_spawn_block_event(command, "r", "/c", None),
        "agent-spawn": lambda: module._write_agent_spawn_block_event("/c", None, "r", {"prompt": command}),
        "api-mutation": lambda: module._write_gh_api_mutation_block_event("/c", None, command),
        "archive": lambda: module._write_archive_protocol_warning_event("/c", command),
        "head-flip": lambda: module._write_head_flip_warning_event("/c", command),
        "unclassified": lambda: module._write_unclassified_command_event("/c", command),
    }


_WRITER_NAMES = ["decision", "claude-spawn", "agent-spawn", "api-mutation", "archive", "head-flip", "unclassified"]


@pytest.mark.parametrize("name", _WRITER_NAMES)
def test_every_sandbox_log_writer_filters_before_it_cuts(sandbox, tmp_path, name):
    for command in (_SECRET_COMMAND, _long(500), _long(300)):
        _writers(sandbox, command)[name]()
    written = _rows(tmp_path / "events") + _rows(tmp_path / "state")
    assert written
    assert VALUE not in written
    assert GITHUB[:12] not in written


def _run_hook(module, monkeypatch, payload) -> int:
    monkeypatch.setattr(sys, "stdin", io.StringIO(json.dumps(payload)))
    with pytest.raises(SystemExit) as stop:
        module.main()
    return int(stop.value.code or 0)


@pytest.mark.parametrize("tool", ["Bash", "Agent"])
def test_the_whole_hook_writes_no_secret(sandbox, tmp_path, monkeypatch, tool):
    tool_input = {"command": _SECRET_COMMAND} if tool == "Bash" else {"prompt": _SECRET_COMMAND}
    cwd = str(tmp_path)
    _run_hook(sandbox, monkeypatch, {"tool_name": tool, "tool_input": tool_input, "cwd": cwd})
    written = _rows(tmp_path / "events")
    assert written
    assert VALUE not in written and GITHUB not in written


def test_a_broken_filter_records_no_command_and_changes_no_answer(sandbox, tmp_path, monkeypatch):
    import hooks.secret_filter as secret_filter

    payload = {"tool_name": "Bash", "tool_input": {"command": f"gh pr merge 5 # {VALUE}"}, "cwd": str(tmp_path)}
    working = _run_hook(sandbox, monkeypatch, payload)

    def boom(_text):
        raise RuntimeError("forced")

    monkeypatch.setattr(secret_filter, "redact", boom)
    monkeypatch.setattr(sandbox, "_TELEMETRY_DIR", tmp_path / "broken")
    assert _run_hook(sandbox, monkeypatch, payload) == working == 2
    written = _rows(tmp_path / "broken")
    assert "secret filter failed" in written
    assert VALUE not in written and "gh pr merge" not in written


def test_a_filter_that_cannot_be_loaded_does_not_stop_the_guard(tmp_path):
    code = (
        "import io, json, sys, pathlib\n"
        "sys.modules['hooks.secret_filter'] = None\n"
        "import hooks.sandbox as s\n"
        f"s._TELEMETRY_DIR = pathlib.Path({str(tmp_path / 'events')!r})\n"
        f"sys.stdin = io.StringIO(json.dumps({{'tool_name': 'Bash', 'tool_input': {{'command': 'gh pr merge 5 # {VALUE}'}}, 'cwd': {str(tmp_path)!r}}}))\n"
        "s.main()\n"
    )
    env = dict(os.environ, AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"), HOME=str(tmp_path))
    done = subprocess.run([sys.executable, "-c", code], cwd=_REPO, env=env, capture_output=True, text=True, timeout=60)
    assert done.returncode == 2, done.stderr
    written = _rows(tmp_path / "events")
    assert written and VALUE not in written


@pytest.mark.parametrize(
    "module_name,call",
    [
        ("repo_scope_warn", lambda m, command: m._log_warn(command, "o/r")),
        ("runaway_loop_guard", lambda m, command: m._log_block(command)),
        ("cosmetic_retry_breaker", lambda m, command: m._log_block("agent", command, 3, "block")),
    ],
    ids=["repo-scope", "runaway-loop", "cosmetic-retry"],
)
def test_the_other_hooks_write_no_secret(tmp_path, monkeypatch, module_name, call):
    module = __import__(f"hooks.{module_name}", fromlist=["_"])
    monkeypatch.setattr(module, "_TELEMETRY_DIR", tmp_path)
    for command in (_SECRET_COMMAND, _long(500), _long(300)):
        call(module, command)
    written = _rows(tmp_path)
    assert written
    assert VALUE not in written
    assert GITHUB[:12] not in written


def test_the_retry_breaker_keeps_secrets_out_of_its_ring_and_message(tmp_path, monkeypatch, capsys):
    import hooks.cosmetic_retry_breaker as module

    command = f"DB_PASSWORD={VALUE} make deploy"
    ring = tmp_path / "ring.jsonl"
    failed = json.dumps({"command": "DB_PASSWORD=***REDACTED*** make deploy", "exit_code": 1})
    ring.write_text(f"{failed}\n{failed}\n")
    monkeypatch.setattr(module, "_ring_path", lambda _agent: ring)
    monkeypatch.setattr(module, "_sentinel_path", lambda _agent: tmp_path / "stop")
    monkeypatch.setattr(module, "_TELEMETRY_DIR", tmp_path / "events")
    monkeypatch.setattr(module, "_gate_enabled", lambda: True)
    monkeypatch.setattr(module, "_HOOK_TIMEOUT_S", 60)
    monkeypatch.setenv("CLAUDE_AGENT_ID", "agent-1")
    monkeypatch.setattr(sys, "stdin", io.StringIO(json.dumps({"tool_name": "Bash", "tool_input": {"command": command}})))
    with pytest.raises(SystemExit) as stop:
        module.main()
    assert stop.value.code == 2
    said = capsys.readouterr().err
    assert "make deploy" in said
    assert VALUE not in said + ring.read_text() + _rows(tmp_path / "events")


def test_saved_test_runs_hold_no_secret(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh = bin_dir / "gh"
    gh.write_text("#!/usr/bin/env bash\necho 1234567890abcdef\n")
    gh.chmod(0o755)
    envelope = json.dumps(
        {"tests_run": [{"command": _SECRET_COMMAND, "exit_code": 0, "stdout_tail": f"DB_PASSWORD={VALUE}"}]}
    )
    env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", FX_PROJECT_ROOT=str(tmp_path), CONTENT=envelope)
    script = (
        f"PR=7 ROLE=t _REPO=o/r; source '{_REPO}/scripts/hooks/post-agent.d/pr-artifacts.sh'"
    )
    subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, timeout=60, check=False)
    saved = "".join(p.read_text() for p in tmp_path.rglob("*.jsonl"))
    assert "stdout_tail" in saved
    assert VALUE not in saved and GITHUB not in saved


# --- names removed from the environment of agents spawn-agent.sh starts ------

_NAMES = [
    "AWS_SECRET_ACCESS_KEY",
    "DB_PASSWORD",
    "SIGNING_PASSPHRASE",
    "GCP_CREDENTIALS",
    "STRIPE_SECRET",
    "LICENSE_KEY",
]


@pytest.mark.parametrize("name", _NAMES)
def test_spawn_agent_removes_the_name(tmp_path, name):
    env = dict(os.environ, AUTONOMOUS_TEAM_REPO="acme/widget", AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path))
    env[name] = VALUE
    env["FX_KEPT_KEY_NAME"] = "kept"
    done = subprocess.run(
        ["bash", str(_REPO / "scripts" / "spawn-agent.sh"), "--role", "executor", "--dry-run-env-dump"],
        env=env, capture_output=True, text=True, timeout=120, check=False,
    )
    assert "FX_KEPT_KEY_NAME=kept" in done.stdout, done.stderr[-2000:]
    assert f"\n{name}=" not in "\n" + done.stdout


@pytest.mark.parametrize("name", ["SIGNING_PASSPHRASE", "GCP_CREDENTIALS", "LICENSE_KEY"])
def test_the_morning_warning_names_it(name):
    sys.path.insert(0, str(_REPO / "scripts" / "lib"))
    from session_keys import likely_keys

    assert likely_keys({name: VALUE}) == [name]


# --- the state folder is private ---------------------------------------------


def _mode(path: Path) -> int:
    return path.stat().st_mode & 0o777


@pytest.fixture
def loose_umask():
    before = os.umask(0o022)
    yield
    os.umask(before)


def _setup(tmp_path: Path, state: Path) -> None:
    project = tmp_path / "project"
    (project / ".autonomous-team").mkdir(parents=True, exist_ok=True)
    (project / ".autonomous-team" / "engine-install.json").write_text("{}\n")
    env = dict(os.environ, SETUP_STATE_REPO_ROOT=str(project), AUTONOMOUS_TEAM_STATE_DIR=str(state), HOME=str(tmp_path))
    done = subprocess.run(
        ["bash", str(_REPO / "scripts" / "setup-state-dir.sh")], env=env, capture_output=True, text=True, timeout=60
    )
    assert done.returncode == 0, done.stderr


@pytest.mark.parametrize("name", [".autonomous-forever-state", "chosen-by-hand"])
def test_a_new_state_folder_is_private(tmp_path, loose_umask, name):
    _setup(tmp_path, tmp_path / name)
    assert _mode(tmp_path / name) == 0o700
    assert (tmp_path / name / "blackboard").is_dir()


def test_an_existing_engine_folder_is_tightened(tmp_path, loose_umask):
    state = tmp_path / ".demo-state"
    (state / "blackboard").mkdir(parents=True)
    _setup(tmp_path, state)
    assert _mode(state) == 0o700


@pytest.mark.parametrize("name,marked", [("shared-folder", True), (".demo-state", False)])
def test_a_folder_the_engine_cannot_call_its_own_keeps_its_mode(tmp_path, loose_umask, name, marked):
    from fx_engine import state_mode

    folder = tmp_path / name
    folder.mkdir()
    if marked:
        (folder / "blackboard").mkdir()
    state_mode.ensure(folder)
    assert _mode(folder) == 0o755


@pytest.mark.parametrize("spelled", ["{}", "{}/"])
def test_a_link_is_not_followed(tmp_path, loose_umask, spelled):
    from fx_engine import state_mode

    target = tmp_path / ".other-state"
    (target / "blackboard").mkdir(parents=True)
    link = tmp_path / ".demo-state"
    link.symlink_to(target)
    state_mode.ensure(spelled.format(link))
    assert _mode(target) == 0o755


def test_the_python_side_creates_it_private(tmp_path, loose_umask):
    env = dict(os.environ, AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "made"), HOME=str(tmp_path))
    env.pop("PYTEST_CURRENT_TEST", None)
    done = subprocess.run(
        [sys.executable, "-c", "from fx_engine import state_paths as s; s.ensure_state_dir()"],
        cwd=_REPO, env=env, capture_output=True, text=True, timeout=60,
    )
    assert done.returncode == 0, done.stderr
    assert _mode(tmp_path / "made") == 0o700
