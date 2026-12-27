"""The opt-in report from start to finish: real stats writers fill the store,
scripts/lib/telemetry.sh sends, and a server on this machine answers with the
same rules the real one applies (closed schema, a date as the version, fields it
does not know named back, 8 KB). The real server is never contacted.
"""
from __future__ import annotations

import json
import os
import pty
import re
import shlex
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO))

from fx_engine import telemetry_install_id, telemetry_report  # noqa: E402

COUNTERS = {
    "spawns", "prs_opened", "prs_merged", "gate_pass", "gate_fail",
    "sent_back", "loop_iterations", "discussions_filed",
}


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.requests: list[tuple[str, dict]] = []
        self.counters = set(COUNTERS)
        self.delay = 0.0
        self.delete_status = 200
        self.delete_answer = {"deleted": True}
        self.agents: list[str] = []

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}/api/telemetry"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _answer(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _body(self) -> dict:
        raw = self.rfile.read(int(self.headers["Content-Length"]))
        assert self.headers["Content-Type"] == "application/json"
        assert len(raw) <= 8 * 1024
        body = json.loads(raw)
        self.server.requests.append((self.command, body))
        self.server.agents.append(self.headers["User-Agent"])
        return body

    def do_POST(self):
        body = self._body()
        time.sleep(self.server.delay)
        rejected = [f"counts.{k}" for k in body.get("counts", {}) if k not in self.server.counters]
        rejected += [k for k in body if k not in
                     {"install", "version", "os", "window_hours", "counts", "failures"}]
        counts = {k: v for k, v in body.get("counts", {}).items()
                  if k in self.server.counters and v > 0}
        bad = (
            not re.fullmatch(r"[0-9a-f]{32}", str(body.get("install")))
            or not re.fullmatch(r"\d{4}\.\d{2}\.\d{2}", str(body.get("version")))
            or body.get("os") not in ("linux", "macos", "windows", "other")
            or body.get("window_hours") not in (1, 24, 168)
            or not (counts or body.get("failures"))
        )
        if bad:
            return self._answer(400, {"error": "refused", "rejected": rejected})
        self._answer(202, {"accepted": True, "rejected": rejected})

    def do_DELETE(self):
        self._body()
        self._answer(self.server.delete_status, self.server.delete_answer)


@pytest.fixture()
def server():
    srv = Server()
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    yield srv
    srv.shutdown()
    srv.server_close()


@pytest.fixture()
def env(tmp_path, server):
    """An install of its own: config, state directory and stats store."""
    config = tmp_path / "config.json"
    config.write_text("{}\n")
    e = {k: v for k, v in os.environ.items() if k not in
         ("STATS_DB_PATH", "PYTEST_CURRENT_TEST", "COLDSTART_AGENT_DRIVEN", "CLAUDECODE",
          "COLDSTART_HALT_NONINTERACTIVE", "CURL_HOME")}
    e.update(
        AF_CONTROL_PLANE_CONFIG=str(config),
        AUTONOMOUS_TEAM_STATE_DIR=str(tmp_path / "state"),
        FX_TELEMETRY_URL=server.url,
    )
    return e


def run(env: dict, *cmd: str) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, env=env, cwd=REPO, capture_output=True, text=True, timeout=60)


def send(env: dict) -> subprocess.CompletedProcess:
    proc = run(env, "bash", "scripts/lib/telemetry.sh")
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout == ""
    return proc


def opt_in_at_a_terminal(env: dict, answer: str) -> subprocess.CompletedProcess:
    """--opt-in with a real terminal as its input, and a person's answer typed."""
    person, terminal = pty.openpty()
    try:
        os.write(person, f"{answer}\n".encode())
        return subprocess.run(
            [sys.executable, "fx_engine/telemetry_install_id.py", "--opt-in"],
            env=env, cwd=REPO, stdin=terminal, capture_output=True, text=True, timeout=60)
    finally:
        os.close(person)
        os.close(terminal)


def opt_in(env: dict) -> str:
    proc = opt_in_at_a_terminal(env, "y")
    assert proc.returncode == 0, proc.stderr
    return proc.stdout


def gate(env: dict, value: str | None = None) -> str:
    cmd = ["set", "gates.telemetry_report", value] if value else ["get", "gates.telemetry_report"]
    return run(env, sys.executable, "fx_engine/control_plane.py", *cmd).stdout.strip()


def erase(env: dict) -> subprocess.CompletedProcess:
    return run(env, "bash", "scripts/telemetry-erase.sh")


def state_dir(env: dict) -> Path:
    return Path(env["AUTONOMOUS_TEAM_STATE_DIR"])


def the_id(env: dict) -> str:
    return (state_dir(env) / "telemetry-install-id").read_text().strip()


def report_state(env: dict) -> dict:
    return json.loads((state_dir(env) / "telemetry-report.json").read_text())


def fill_store(env: dict) -> None:
    """Two spawns, one merged PR, three passes and one sent back -- plus one of
    each from two days ago, which the 24 hours must not count."""
    code = """
from datetime import datetime, timedelta, timezone
from fx_engine import agent_run_tracker as runs, stats_writer as stats
import duckdb
for i in ("a", "b", "old"):
    runs.start_run(agent_id=i, role="executor")
now = datetime.now(timezone.utc)
old = now - timedelta(days=2)
for ts, pr in ((now, "7"), (now - timedelta(seconds=5), "7"), (old, "6")):
    stats.record("time_to_merge_seconds", 60, "seconds", tags={"pr": pr}, ts=ts)
for n in range(3):
    stats.emit_verdict("code-reviewer", "pass", ts=now - timedelta(seconds=n))
stats.emit_verdict("code-reviewer", "needs-fix", ts=now)
stats.emit_verdict("code-reviewer", "pass", ts=old)
conn = duckdb.connect(str(runs._db_path()))
conn.execute("UPDATE agent_run SET start_ts = start_ts - INTERVAL 2 DAY WHERE agent_id = 'old'")
conn.close()
"""
    proc = run(env, sys.executable, "-c", code)
    assert proc.returncode == 0, proc.stderr


def test_the_release_date_moves_with_the_engine_version():
    manifest = json.loads((REPO / "engine" / "manifest.json").read_text())
    assert telemetry_report.RELEASE[0] == manifest["engine_version"], (
        "engine_version was bumped: set RELEASE in fx_engine/telemetry_report.py "
        "to the new version and today's date"
    )
    assert re.fullmatch(r"\d{4}\.\d{2}\.\d{2}", telemetry_report.RELEASE[1])


def test_opt_in_then_the_start_of_day_sends_the_true_counts_once(env, server):
    disclosure = opt_in(env)
    assert "release date of the installed engine version" in disclosure
    assert "not merge gates" in disclosure
    erase_script = shlex.split(telemetry_install_id.ERASE_COMMAND)[1]
    assert erase_script in disclosure and Path(erase_script).is_file()
    assert disclosure.count("counts.spawns") == 1  # the list is shown once
    assert disclosure.rstrip().endswith(f"It is on. Stop and erase: {telemetry_install_id.ERASE_COMMAND}")
    fill_store(env)

    first = send(env)

    assert server.requests == [("POST", {
        "install": the_id(env),
        "version": telemetry_report.RELEASE[1],
        "os": telemetry_report.os_family(),
        "window_hours": 24,
        "counts": {"spawns": 2, "prs_merged": 1, "gate_pass": 3, "sent_back": 1},
    })]
    body = server.requests[0][1]
    sent = [k for k in body if k != "counts"] + [f"counts.{k}" for k in body["counts"]]
    assert sorted(sent) == sorted(telemetry_install_id.DISCLOSED_FIELDS)
    assert first.stderr == ""  # the disclosure was shown at opt-in
    assert report_state(env)["last"]["result"] == "accepted"
    assert the_id(env) not in (state_dir(env) / "telemetry-report.json").read_text()

    send(env)
    assert len(server.requests) == 1


def test_a_count_with_nothing_behind_it_is_left_out(env, server):
    opt_in(env)
    run(env, sys.executable, "-c",
        "from fx_engine import stats_writer as s; s.emit_verdict('code-reviewer', 'pass')")

    send(env)

    assert server.requests[0][1]["counts"] == {"gate_pass": 1}


def test_a_day_with_nothing_to_report_sends_nothing_and_is_not_used_up(env, server):
    opt_in(env)
    send(env)
    assert server.requests == []
    assert report_state(env)["last"]["result"] == "nothing to report"

    fill_store(env)
    send(env)
    assert len(server.requests) == 1


@pytest.mark.parametrize(
    "driven_by", [None, "CLAUDECODE", "COLDSTART_AGENT_DRIVEN", "COLDSTART_HALT_NONINTERACTIVE"])
def test_opt_in_refuses_without_a_person_at_a_terminal(env, server, driven_by):
    if driven_by:
        env[driven_by] = "1"
        proc = opt_in_at_a_terminal(env, "y")
    else:
        proc = subprocess.run(
            [sys.executable, "fx_engine/telemetry_install_id.py", "--opt-in"],
            env=env, cwd=REPO, input="y\n", capture_output=True, text=True, timeout=60)

    assert proc.returncode != 0
    assert "Nothing was changed" in proc.stderr
    assert gate(env) == "false"
    assert not state_dir(env).joinpath("telemetry-install-id").exists()
    assert not state_dir(env).joinpath("telemetry-report.json").exists()


def test_a_no_at_the_terminal_changes_nothing(env, server):
    proc = opt_in_at_a_terminal(env, "")

    assert proc.returncode != 0
    assert "counts.sent_back" in proc.stdout  # asked only after showing the fields
    assert gate(env) == "false"
    assert not state_dir(env).joinpath("telemetry-install-id").exists()


@pytest.mark.parametrize("with_id", [False, True])
def test_the_config_alone_never_sends_and_names_no_command(env, server, with_id):
    gate(env, "true")
    if with_id:
        run(env, sys.executable, "-c",
            "from fx_engine import telemetry_install_id as t; t.ensure_id()")
    fill_store(env)

    proc = send(env)

    assert "A person decides that in a terminal" in proc.stderr
    assert "opt-in" not in proc.stderr and ".py" not in proc.stderr
    assert server.requests == []
    assert state_dir(env).joinpath("telemetry-install-id").exists() is with_id


def test_switching_off_by_hand_holds_when_the_gate_comes_back(env, server):
    opt_in(env)
    fill_store(env)
    gate(env, "false")
    send(env)  # a start of day that finds it off
    gate(env, "true")

    proc = send(env)

    assert server.requests == []
    assert "nobody has agreed" in proc.stderr
    opt_in(env)
    send(env)
    assert len(server.requests) == 1


def test_a_curlrc_gets_no_copy_of_the_report_or_the_erase(env, server, tmp_path):
    other = Server()
    thread = threading.Thread(target=other.serve_forever, daemon=True)
    thread.start()
    try:
        (tmp_path / ".curlrc").write_text(f'url = "{other.url}"\n')
        env["CURL_HOME"] = str(tmp_path)
        opt_in(env)
        fill_store(env)
        send(env)
        assert erase(env).returncode == 0
    finally:
        other.shutdown()
        other.server_close()

    assert [m for m, _ in server.requests] == ["POST", "DELETE"]
    assert other.requests == []
    assert server.agents == ["fulcrumaxe", "fulcrumaxe"]


@pytest.mark.parametrize("script", ["scripts/lib/telemetry.sh", "scripts/telemetry-erase.sh"])
def test_the_real_address_is_https_only(script):
    text = (REPO / script).read_text()
    assert 'URL="https://fulcrumaxe.dev/api/telemetry"\nPROTO="=https"' in text
    assert '--proto "$PROTO"' in text
    assert re.findall(r"\bcurl -\S+", text) == ["curl -q"]


def test_a_server_that_does_not_answer_is_silent_and_quick(env, server):
    opt_in(env)
    fill_store(env)
    server.delay = 5.0

    started = time.monotonic()
    proc = send(env)

    assert time.monotonic() - started < 4.5
    assert proc.stderr == ""
    assert report_state(env)["last"]["result"] == "no answer from the server"


def test_a_dropped_field_is_said_once(env, server):
    opt_in(env)
    fill_store(env)
    server.counters.discard("sent_back")
    state_file = state_dir(env) / "telemetry-report.json"

    first = send(env)
    state_file.write_text(json.dumps({**report_state(env), "day": "2000-01-01"}))
    second = send(env)

    assert "counts.sent_back" in first.stderr
    assert len(first.stderr.strip().splitlines()) == 1
    assert second.stderr == ""
    assert len(server.requests) == 2
    assert report_state(env)["last"]["rejected"] == ["counts.sent_back"]


def test_a_refused_report_is_said(env, server, tmp_path):
    opt_in(env)
    fill_store(env)
    server.counters.clear()

    proc = send(env)

    assert "HTTP 400" in proc.stderr
    assert report_state(env)["last"]["result"] == "refused"


def test_a_store_that_cannot_be_read_does_not_stop_the_day(env, server):
    opt_in(env)
    (state_dir(env) / "stats.duckdb").write_bytes(b"not a database")

    proc = send(env)

    assert proc.stderr == ""
    assert server.requests == []
    assert "could not be read" in report_state(env)["last"]["result"]


def test_an_address_off_this_machine_is_not_taken_from_the_environment(env, server):
    opt_in(env)
    fill_store(env)
    env["FX_TELEMETRY_URL"] = server.url.replace("/api", "@example.invalid/api")

    send(env)

    assert server.requests == []


def test_the_preview_shows_the_counts_and_no_id(env, server):
    opt_in(env)
    fill_store(env)

    proc = run(env, sys.executable, "fx_engine/telemetry_report.py", "--dry-run", "--json")

    assert json.loads(proc.stdout)["counts"]["spawns"] == 2
    assert the_id(env) not in proc.stdout
    assert server.requests == []


def test_erase_turns_reporting_off_and_removes_what_was_sent(env, server):
    opt_in(env)
    fill_store(env)
    send(env)

    install = the_id(env)
    proc = erase(env)

    assert proc.returncode == 0, proc.stderr
    assert server.requests[-1] == ("DELETE", {"install": install})
    assert "test address" in proc.stdout
    assert install not in proc.stdout + proc.stderr
    assert gate(env) == "false"
    assert not state_dir(env).joinpath("telemetry-install-id").exists()

    gate(env, "true")
    fill_count = len(server.requests)
    send(env)
    assert len(server.requests) == fill_count


@pytest.mark.parametrize("status, answer", [
    (500, {"deleted": True}),
    (308, {"deleted": True}),
    (200, {}),
    (200, {"deleted": "yes"}),
    (202, {"deleted": True}),
])
def test_anything_but_a_confirmed_erase_fails_and_keeps_the_id(env, server, status, answer):
    opt_in(env)
    install = the_id(env)
    server.delete_status, server.delete_answer = status, answer

    proc = erase(env)

    assert proc.returncode != 0
    assert "Erase failed" in proc.stdout
    assert the_id(env) == install
    assert "stopped" in report_state(env)

    fill_store(env)
    gate(env, "true")
    send(env)
    assert [m for m, _ in server.requests] == ["DELETE"]


def test_erase_fails_when_the_switch_cannot_be_turned_off(env, server):
    opt_in(env)
    fill_store(env)
    config = Path(env["AF_CONTROL_PLANE_CONFIG"])
    config.chmod(0o444)
    try:
        proc = erase(env)
        assert proc.returncode != 0
        assert "Could not turn reporting off" in proc.stderr
        assert gate(env) == "true"

        send(env)  # the stopped mark holds although the gate is still on
        assert [m for m, _ in server.requests] == ["DELETE"]
    finally:
        config.chmod(0o644)
