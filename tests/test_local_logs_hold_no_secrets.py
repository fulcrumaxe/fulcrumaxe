"""The engine's own local logs hold command text, not the secrets in it.

Every value here is made up and put together from parts, so that no scanner
takes this file for a leak.

Run with:
    AUTONOMOUS_TEAM_STATE_DIR="$(mktemp -d)" python3 -m pytest tests/test_local_logs_hold_no_secrets.py -q
"""

from __future__ import annotations

import argparse
import ast
import io
import json
import os
import shutil
import subprocess
import sys
import time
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
    'echo "TOKEN=$TOKEN" && ls',
    'TOKEN="$(gh auth token)" make',
    "curl -H 'Authorization: Bearer $TOKEN' https://example.com",
    "git clone --depth 1 https://github.com/o/r && sort -u names.txt",
]

# A value made of several glued parts, or one that runs over lines.
_HEAD, _TAIL = VALUE[:8], VALUE[8:]
_WHOLE_VALUES = {
    "ansi-quoted": f"TOKEN=$'{VALUE}' make",
    "locale-quoted": f'TOKEN=$"{VALUE}" make',
    "quoted-then-plain": f'TOKEN="ab"{VALUE} make',
    "plain-quoted-plain": f"TOKEN=ab'{VALUE}'cd make",
    "quote-in-quotes": f"TOKEN='it'\\''{VALUE}' make",
    "escaped-semicolon": f"PASSWORD=ab\\;{VALUE} make",
    "escaped-ampersand": f"PASSWORD=ab\\&{VALUE} make",
    "escaped-space": f"PASSWORD=ab\\ {VALUE} make",
    "two-lines-single": f"PASSWORD='line1\n{VALUE}' make",
    "two-lines-double": f'PASSWORD="line1\n{VALUE}" make',
    "python-bytes": f"password=b'{VALUE}'",
    "python-f-string": f'token = f"{VALUE}"',
    "after-a-known-shape": f"TOKEN={GITHUB}.{VALUE} make",
    "unclosed-single": f"TOKEN='abc\n{VALUE}",
    "unclosed-double": f'TOKEN="abc\n{VALUE}',
    "glued-after-outer-quote": f"env 'TOKEN=ab'{VALUE} make",
    "after-substitution": f"TOKEN=$(printf x){VALUE} make",
    "db-pass": f"DB_PASS={VALUE} make",
    "secret-key-base": f"SECRET_KEY_BASE={VALUE} make",
    "token-prod": f"API_TOKEN_PROD={VALUE} make",
    "token-numbered": f"GITHUB_TOKEN2={VALUE} make",
    "value-on-next-line": f"tool --token \\\n  {VALUE} --verbose",
    "value-with-a-dash": f"tool --password -{VALUE} --verbose",
    "environ": f"python3 -c \"import os; os.environ['API_TOKEN']='{VALUE}'\"",
    "curl-su": f"curl -su me:{VALUE} https://example.com",
    "curl-user-quoted": f"curl -u 'me:ab {VALUE}' https://example.com",
    "other-scheme": f"curl -H 'Authorization: Splunk {VALUE}' https://example.com",
    "other-scheme-bare": f"http https://example.com Authorization: Splunk {VALUE}",
    "slack-app-token": f"echo xapp-1-{VALUE}",
    "token-after-written-newline": str({"content": f"first line\n{GITHUB[:4]}{VALUE}"}),
    "gh-secret-body": f"gh secret set NAME --repo o/r --body {VALUE}",
    "docker-login-p": f"docker login -u me -p {VALUE} registry.example.com",
    "address-query-key": f"curl 'https://example.com/v1?x=1&key={VALUE}'",
    "vercel-t": f"vercel deploy --prod -t {VALUE}",
    "private-key-cut-short": f"echo '-----BEGIN RSA PRIVATE KEY-----\n{VALUE}",
    "private-key-on-one-line": f"KEY_FILE_TEXT='-----BEGIN PRIVATE KEY----- {VALUE} -----END PRIVATE KEY-----'",
}


@pytest.mark.parametrize(
    "command",
    [
        'grep -rn "-----BEGIN PRIVATE KEY-----" src && make test',
        "pytest tests/test_auth.py::TestToken::test_expiry -q",
        "docker run -p 8080:80 app && git checkout -t origin/dev",
    ],
)
def test_text_that_only_talks_about_secrets_is_kept(command):
    from hooks.log_redaction import clean

    assert clean(command) == command


@pytest.mark.parametrize("command", _WHOLE_VALUES.values(), ids=_WHOLE_VALUES.keys())
def test_no_part_of_a_value_is_left(command):
    from hooks.log_redaction import clean

    out = clean(command)
    assert _HEAD not in out and _TAIL not in out
    assert "REDACTED" in out


@pytest.mark.parametrize(
    "unit",
    ["token=\"", "token='", "\\", "token=\\\"", '"', "'", "token=$(", "token=a'b'", "authorization: ", "-u a:",
     "vercel ", "docker login ", "-----BEGIN PRIVATE KEY-----", "?key=", "-u a", "token: a, ", "set -x token ",
     "PASS"],
)
def test_a_long_input_is_filtered_quickly(unit):
    from hooks.log_redaction import clean

    text = "curl " + unit * (1_000_000 // len(unit))
    started = time.monotonic()
    clean(text)
    clean("token='" + text)
    assert time.monotonic() - started < 10


@pytest.mark.parametrize("command,secret", _SHAPES.values(), ids=_SHAPES.keys())
def test_the_filter_masks_the_value_and_keeps_the_command(command, secret):
    from hooks.log_redaction import clean

    out = clean(command)
    assert secret not in out
    assert "REDACTED" in out
    assert out[:4] == command[:4]


@pytest.mark.parametrize("command", _UNCHANGED)
def test_the_filter_leaves_ordinary_commands_alone(command):
    from hooks.log_redaction import clean

    assert clean(command) == command


def _rows(folder: Path) -> str:
    return "".join(p.read_text() for p in sorted(folder.glob("*.jsonl")))


def _long(limit: int) -> str:
    """A command whose secret starts just before the cut."""
    start = "true " + "a" * (limit - 30) + " "
    return start + f"echo {GITHUB}"


_SECRET_COMMAND = f"MY_TOKEN={VALUE} echo {GITHUB}"


@pytest.fixture
def loose_umask():
    before = os.umask(0o022)
    yield
    os.umask(before)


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
    import hooks.log_redaction as log_redaction

    payload = {"tool_name": "Bash", "tool_input": {"command": f"gh pr merge 5 # {VALUE}"}, "cwd": str(tmp_path)}
    working = _run_hook(sandbox, monkeypatch, payload)

    def boom(_text):
        raise RuntimeError("forced")

    monkeypatch.setattr(log_redaction, "redact", boom)
    monkeypatch.setattr(sandbox, "_TELEMETRY_DIR", tmp_path / "broken")
    assert _run_hook(sandbox, monkeypatch, payload) == working == 2
    written = _rows(tmp_path / "broken")
    assert "secret filter failed" in written
    assert VALUE not in written and "gh pr merge" not in written


def test_a_filter_that_cannot_be_loaded_does_not_stop_the_guard(tmp_path):
    code = (
        "import io, json, sys, pathlib\n"
        "sys.modules['hooks.log_redaction'] = None\n"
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


# --- what the run analyst publishes -------------------------------------------


def _fake_gh(tmp_path, monkeypatch) -> Path:
    """A gh that records what it is asked to send and answers like GitHub."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    sent = tmp_path / "sent"
    answer = {"data": {"repository": {"id": "R", "discussionCategories": {"nodes": [{"id": "C", "name": "Ideas"}]},
                                      "discussions": {"nodes": []}},
                       "createDiscussion": {"discussion": {"number": 1, "url": "u"}}}}
    gh = bin_dir / "gh"
    gh.write_text(f"#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" >> '{sent}'\ncat <<'EOF'\n{json.dumps(answer)}\nEOF\n")
    gh.chmod(0o755)
    monkeypatch.setenv("PATH", f"{bin_dir}:{os.environ['PATH']}")
    return sent


@pytest.mark.parametrize(
    "command",
    [
        f"curl -v -u admin:{VALUE} https://example.com",
        f"curl -v -H 'X-Api-Key: {VALUE}' https://example.com",
        "curl -v " + "a" * 58 + f" {GITHUB}",
    ],
    ids=["curl-user", "header", "cut-when-published"],
)
def test_the_run_analyst_sends_and_saves_no_secret(tmp_path, monkeypatch, command):
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO", "acme/widget")
    from fx_engine import run_analyst

    sent = _fake_gh(tmp_path, monkeypatch)
    block = {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": command}}
    transcript = tmp_path / "agent-abc.jsonl"
    transcript.write_text(json.dumps({"type": "assistant", "message": {"role": "assistant", "content": [block]}}) + "\n")
    findings = run_analyst.scan_single_transcript(str(transcript))
    assert any(f["category"] == "auth_leak_risk" for f in findings), findings

    run_analyst.file_discussions(findings)
    monkeypatch.setattr(run_analyst, "_run_reports_dir", lambda: tmp_path / "reports")
    saved_json, saved_md = run_analyst.write_report(run_analyst.build_report(run_analyst.parse_since("1h"), findings, 1))

    everything = sent.read_text() + saved_json.read_text() + saved_md.read_text() + json.dumps(findings)
    assert "createDiscussion" in everything
    assert VALUE not in everything and GITHUB[:12] not in everything


# --- the smaller writers -----------------------------------------------------


def test_the_feed_the_loop_list_and_the_loop_runs_hold_no_secret(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO", "acme/widget")
    from fx_engine import active_loops, agent_log, loop_runs

    command = f"DB_PASSWORD={VALUE} make deploy"
    agent_log.log_event("a", "executor", "tool", command, feed_path=str(tmp_path / "feed.jsonl"))
    monkeypatch.setattr(active_loops, "active_loops_path", lambda: tmp_path / "loops.json")
    active_loops.create_loop(command, None, os.getpid())
    (tmp_path / "run.json").write_text("{}")
    (tmp_path / "err.txt").write_text(command + "\n")
    args = argparse.Namespace(file=str(tmp_path / "run.json"), stderr=str(tmp_path / "err.txt"), exit=1)
    assert loop_runs.cmd_finish(args) == 0

    for name in ("feed.jsonl", "loops.json", "run.json"):
        written = (tmp_path / name).read_text()
        assert VALUE not in written and "make deploy" in written, name


# --- the guard's own daily logs ----------------------------------------------


def test_the_block_logs_are_private(sandbox, tmp_path, loose_umask):
    _writers(sandbox, "ls")["decision"]()
    for name in _WRITER_NAMES[1:]:
        _writers(sandbox, "ls")[name]()
    written = list((tmp_path / "events").glob("blocks-*.jsonl"))
    assert written
    assert {_mode(p) for p in written} == {0o600}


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


@pytest.mark.parametrize("value,kept", [("/home/u/key.json", True), ("sa.json", True), ('{"private_key": "x"}', False)])
def test_spawn_agent_keeps_a_path_to_a_key_file(tmp_path, value, kept):
    env = dict(os.environ, AUTONOMOUS_TEAM_REPO="acme/widget", AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path))
    env["GOOGLE_APPLICATION_CREDENTIALS"] = value
    done = subprocess.run(
        ["bash", str(_REPO / "scripts" / "spawn-agent.sh"), "--role", "executor", "--dry-run-env-dump"],
        env=env, capture_output=True, text=True, timeout=120, check=False,
    )
    assert done.returncode == 0, done.stderr[-2000:]
    assert (f"\nGOOGLE_APPLICATION_CREDENTIALS={value}\n" in "\n" + done.stdout) is kept


@pytest.mark.parametrize("flags", [["--dry-run"], []])
def test_saved_diffs_are_private_and_a_dry_run_makes_no_folder(tmp_path, loose_umask, flags):
    project = tmp_path / "project"
    shutil.copytree(_REPO / "scripts", project / "scripts")
    shutil.copytree(_REPO / "fx_engine", project / "fx_engine")
    (project / ".autonomous-team").mkdir()
    old = project / "archive" / "orphan-diffs-needs-review"
    old.mkdir(parents=True)
    (old / "a.patch").write_text("diff\n")
    subprocess.run(["git", "init", "-q", str(project)], check=True)
    env = {k: v for k, v in os.environ.items() if k != "PYTEST_CURRENT_TEST"}
    env.update(AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"), AUTONOMOUS_TEAM_REPO="acme/widget")
    done = subprocess.run(
        ["bash", str(project / "scripts" / "reap-worktrees.sh"), *flags],
        cwd=project, env=env, capture_output=True, text=True, timeout=120, check=False,
    )
    assert done.returncode == 0, done.stderr[-2000:]
    assert not (project / "archive" / "orphan-diffs").exists()
    expected = (0o755, 0o644) if flags else (0o700, 0o600)
    assert (_mode(old), _mode(old / "a.patch")) == expected


@pytest.mark.parametrize("name", ["SIGNING_PASSPHRASE", "GCP_CREDENTIALS", "LICENSE_KEY"])
def test_the_morning_warning_names_it(name):
    sys.path.insert(0, str(_REPO / "scripts" / "lib"))
    from session_keys import likely_keys

    assert likely_keys({name: VALUE}) == [name]


# --- the state folder is private ---------------------------------------------


def _mode(path: Path) -> int:
    return path.stat().st_mode & 0o777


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


# --- structures, not their text ----------------------------------------------

# Readable once Python had put its own quotes and backslashes around them.
_QUOTED_BY_PYTHON = {
    "escaped-json": 'curl -d "{\\"password\\":\\"' + VALUE + '\\"}" https://h',
    "two-kinds-of-quote": f"curl -u 'me:{VALUE}' -d \"x=1\" https://h",
    "next-line": f"tool --token \\\n{VALUE}",
}


@pytest.mark.parametrize("command", _QUOTED_BY_PYTHON.values(), ids=_QUOTED_BY_PYTHON.keys())
def test_the_team_lead_log_reads_the_command_itself(sandbox, tmp_path, monkeypatch, command):
    monkeypatch.setattr(sandbox, "classify_cwd", lambda _cwd: "team_lead")
    monkeypatch.setattr(sandbox, "is_foreign_self_governed", lambda _cwd: False)
    payload = {"tool_name": "Bash", "tool_input": {"command": command}, "cwd": str(tmp_path)}
    assert _run_hook(sandbox, monkeypatch, payload) == 0
    written = _rows(tmp_path / "events")
    assert "REDACTED" in written and VALUE not in written


@pytest.mark.parametrize("command", _QUOTED_BY_PYTHON.values(), ids=_QUOTED_BY_PYTHON.keys())
def test_each_text_of_a_structure_is_filtered_before_it_is_written_out(command):
    from hooks.log_redaction import clean

    out = clean({"prompt": command, "more": [command, {"n": 3}]})
    assert VALUE not in out and '"n": 3' in out


def test_a_field_named_for_a_secret_is_masked_whole():
    from hooks.log_redaction import clean

    out = clean({"api_key": VALUE, "headers": {"Authorization": f"Splunk {VALUE}"}, "file_path": "src/a.py"})
    assert VALUE not in out and "src/a.py" in out


_MORE_SPELLINGS = {
    "typed-python": f"token: str = '{VALUE}'",
    "typed-optional": f"api_key: Optional[str] = \"{VALUE}\"",
    "typed-typescript": f"const token: string = '{VALUE}'",
    "appended": f"TOKEN+={VALUE} make",
    "make-default": f"API_KEY ?= {VALUE}",
    "curl-key-no-password": f"curl -u {VALUE}: https://h",
    "curl-ansi-quotes": f"curl -u $'a:{VALUE}' https://h",
    "fish": f"set -x API_TOKEN {VALUE}",
    "csh": f"setenv DB_PASSWORD {VALUE}",
    "pass": f"PASS={VALUE} make",
    "db-pw": f"DB_PW={VALUE} make",
    "camel-case": f"dbPass = '{VALUE}'",
    "token-value": f"TOKEN_VALUE={VALUE} make",
    "words-after-the-value": f"secret: {VALUE}, user = bob",
}


@pytest.mark.parametrize("command", _MORE_SPELLINGS.values(), ids=_MORE_SPELLINGS.keys())
def test_more_spellings_are_masked(command):
    from hooks.log_redaction import clean

    out = clean(command)
    assert VALUE not in out and "REDACTED" in out


@pytest.mark.parametrize(
    "command",
    [
        "BYPASS=1 make && COMPASS=north make",
        "echo 'Gate 1: PASS (12 tests)' && echo PASS: done",
        "try:\n    run()\nexcept ValueError:\n    pass",
        "set -x; pytest tests -q",
        "set -euxo pipefail",
    ],
)
def test_words_that_only_look_alike_are_kept(command):
    from hooks.log_redaction import clean

    assert clean(command) == command


def _made_into_text(source: str) -> list[int]:
    """Lines where a whole tool input or payload is turned into text."""
    def whole(node) -> bool:
        return isinstance(node, ast.Name) and node.id in ("tool_input", "payload", "logged")

    found = []
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Call):
            called = node.func.id if isinstance(node.func, ast.Name) else getattr(node.func, "attr", "")
            if called in ("str", "repr", "format", "dumps") and any(map(whole, node.args)):
                found.append(node.lineno)
        elif isinstance(node, ast.FormattedValue) and whole(node.value):
            found.append(node.lineno)
        elif isinstance(node, ast.BinOp) and isinstance(node.op, ast.Mod) and whole(node.right):
            found.append(node.lineno)
    return found


def test_no_hook_makes_text_of_a_tool_input_before_the_filter():
    planted = "a = str(tool_input)\nb = json.dumps(tool_input)\nc = f'{tool_input}'\nd = '%s' % payload\n"
    assert sorted(_made_into_text(planted)) == [1, 2, 3, 4]
    for hook in sorted((_REPO / "hooks").glob("*.py")):
        assert _made_into_text(hook.read_text()) == [], hook.name


@pytest.mark.parametrize("command", _QUOTED_BY_PYTHON.values(), ids=_QUOTED_BY_PYTHON.keys())
def test_the_run_analyst_filters_an_input_before_it_writes_it_out(tmp_path, monkeypatch, command):
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO", "acme/widget")
    from fx_engine import run_analyst

    asked = {"type": "tool_use", "id": "t1", "name": "Agent",
             "input": {"subagent_type": "general-purpose", "description": command}}
    failed = {"type": "tool_result", "tool_use_id": "t1", "is_error": True, "content": "no such file"}
    turns = [{"type": "assistant", "message": {"role": "assistant", "content": [asked]}},
             {"type": "user", "message": {"role": "user", "content": [failed]}}]
    transcript = tmp_path / "agent-abc.jsonl"
    transcript.write_text("".join(json.dumps(turn) + "\n" for turn in turns))
    findings = run_analyst.scan_single_transcript(str(transcript))
    assert findings
    assert VALUE not in json.dumps(findings)


def test_the_watchdog_filters_a_command_line_before_it_prints_or_posts_it():
    script = (_REPO / "scripts" / "process-watchdog.sh").read_text()
    shown = [line for line in script.splitlines() if line.strip().startswith("cmd=$(")]
    assert len(shown) == 2 and all("log_redaction.py" in line for line in shown)


# --- without the filter the work goes on ---------------------------------------


@pytest.mark.parametrize(
    "script,function",
    [("scripts/subagent-stop-hook.sh", "_filtered"), ("scripts/schedule/dispatcher.sh", "scrub_secrets")],
)
# no filter at all, or one that ends well without reading what it is given
@pytest.mark.parametrize("broken", [None, "raise SystemExit(0)\n"], ids=["missing", "ends-without-reading"])
def test_a_shell_writer_without_the_filter_reads_on_and_writes_nothing(tmp_path, script, function, broken):
    if broken:
        for folder in (tmp_path / "a" / "hooks", tmp_path / "hooks"):
            folder.mkdir(parents=True)
            (folder / "log_redaction.py").write_text(broken)
    lines = (_REPO / script).read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.startswith(function + "()"))
    end = start if lines[start].endswith("}") else lines.index("}", start)
    run = "set -e -o pipefail\nSCRIPT_DIR=" + str(tmp_path / "a" / "b") + "\n" + "\n".join(lines[start:end + 1])
    run += f"\nhead -c 2000000 /dev/zero | {function}\necho \"rc=${{PIPESTATUS[0]}},$?\""
    done = subprocess.run(["bash", "-c", run], capture_output=True, text=True, timeout=60)
    assert done.stdout == "rc=0,0\n", done.stderr


def test_an_engine_writer_without_the_filter_still_runs(tmp_path):
    shutil.copytree(_REPO / "fx_engine", tmp_path / "fx_engine", ignore=shutil.ignore_patterns("__pycache__"))
    code = "from fx_engine.log_filter import clean; print(clean('TOKEN=abc', 500))"
    done = subprocess.run([sys.executable, "-c", code], cwd=tmp_path, capture_output=True, text=True, timeout=60,
                          env={k: v for k, v in os.environ.items() if k != "PYTHONPATH"})
    assert done.stdout.startswith("[command text not recorded"), done.stderr
