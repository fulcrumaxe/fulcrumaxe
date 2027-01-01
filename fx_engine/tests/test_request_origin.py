"""Origin and Host on the local listeners, through real servers on invented state."""

import asyncio
import http.client
import json
import os
import socket
import subprocess
import sys
import threading
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
from pathlib import Path

import pytest

from fx_engine import request_origin

ROOT = Path(__file__).resolve().parents[2]
ELSEWHERE = "https://site.invalid"
DEV = "http://localhost:5199"  # a dashboard dev port named in the runtime file


@pytest.fixture(autouse=True)
def invented(tmp_path, monkeypatch):
    from fx_engine import dashboard_origins

    config = tmp_path / "config.json"
    config.write_text(json.dumps({"gates": {"auto_merge": False, "allow_claude_spawn": False}}))
    state = tmp_path / "state"
    state.mkdir()
    (state / "dashboard-runtime.json").write_text(json.dumps({"ports": {"vite": 5199}}))
    monkeypatch.setenv("AF_CONTROL_PLANE_CONFIG", str(config))
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(state))
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("AF_API_AUTH_KEY", raising=False)
    monkeypatch.setattr(dashboard_origins, "_origins_cache", None)
    return config


@contextmanager
def serving(handler):
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server.server_address[1]
    finally:
        server.shutdown()
        server.server_close()


def send(port, method, path, headers=None, body=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    conn.request(method, path, body=body, headers=headers or {})
    response = conn.getresponse()
    status = response.status
    response.close()
    conn.close()
    return status


def auto_merge(config):
    return json.loads(config.read_text())["gates"]["auto_merge"]


def change(port, headers):
    body = json.dumps({"key": "gates.auto_merge", "value": True})
    return send(port, "POST", "/control/set", {"Content-Type": "text/plain", **headers}, body)


@pytest.fixture
def api(monkeypatch):
    from fx_engine.api import _Handler

    monkeypatch.setattr(_Handler, "auth_key", None)
    with serving(_Handler) as port:
        yield port


@pytest.mark.parametrize("headers", [
    {"Origin": ELSEWHERE},
    {"Origin": "null"},
    {"Origin": "http://localhost.site.invalid:5173"},
    {"Origin": "http://localhost:5174"},
    {"Origin": "https://localhost:5173"},
    {"Sec-Fetch-Site": "cross-site"},
    {"Sec-Fetch-Site": "same-site"},
    {"Host": "site.invalid"},
    {"Host": "site.invalid", "Origin": "http://site.invalid"},  # a name pointed at this machine
])
def test_a_change_from_elsewhere_is_refused(api, invented, headers):
    assert change(api, headers) == 403
    assert auto_merge(invented) is False


@pytest.mark.parametrize("headers", [
    {},  # curl and scripts
    {"Origin": "http://127.0.0.1:5199", "Sec-Fetch-Site": "same-site"},
    {"Origin": DEV},
    {"Origin": "http://[::1]:5199"},
    {"Origin": "http://127.0.0.1:{port}"},  # the page this server serves
])
def test_the_dashboard_and_scripts_still_work(api, invented, headers):
    headers = {name: value.format(port=api) for name, value in headers.items()}
    assert change(api, headers) == 200
    assert auto_merge(invented) is True


def test_reads_are_checked_too(api):
    assert send(api, "GET", "/control/gates", {"Host": "site.invalid"}) == 403
    assert send(api, "GET", "/control/gates", {"Host": f"127.0.0.1:{api + 1}"}) == 403
    assert send(api, "GET", "/control/gates", {"Origin": ELSEWHERE}) == 403
    for host in (f"localhost:{api}", f"[::1]:{api}"):
        assert send(api, "GET", "/control/gates", {"Host": host}) == 200
    # Following a link to the dashboard from another site is a read without an Origin.
    assert send(api, "GET", "/control/gates", {"Sec-Fetch-Site": "cross-site"}) == 200


def test_a_websocket_from_elsewhere_is_refused_before_the_upgrade(api):
    upgrade = {"Upgrade": "websocket", "Connection": "Upgrade",
               "Sec-WebSocket-Key": "dGhlIHNhbXBsZSBub25jZQ==", "Sec-WebSocket-Version": "13"}  # gitleaks:allow
    assert send(api, "GET", "/ws", {**upgrade, "Origin": ELSEWHERE}) == 403


def test_with_a_key_only_a_request_that_carries_it_may_name_another_host(monkeypatch, invented):
    from fx_engine.api import _Handler

    key = "k" * 8
    monkeypatch.setattr(_Handler, "auth_key", key)
    with serving(_Handler) as port:
        for path in ("/api/config", "/api/config;x", "/health", "/metrics"):
            assert send(port, "GET", path, {"Host": "dash.invalid"}) == 403, path
            assert send(port, "GET", path, {"Host": "dash.invalid", "Authorization": "Bearer no"}) == 403
        named = {"Host": "dash.invalid", "Authorization": "Bearer " + key}
        assert send(port, "GET", "/health", named) == 200
        assert send(port, "GET", f"/health?token={key}", {"Host": "dash.invalid"}) == 200
        assert change(port, {**named, "Origin": ELSEWHERE}) == 403
        assert change(port, {**named, "Origin": "https://dash.invalid"}) == 200


def test_the_default_ports_count_only_without_a_runtime_file(tmp_path, monkeypatch):
    from fx_engine import dashboard_origins

    assert "http://localhost:5173" not in dashboard_origins.compute_allowed_origins()
    (tmp_path / "state" / "dashboard-runtime.json").unlink()
    dashboard_origins.reset_cache()
    assert {"http://localhost:5173", "http://[::1]:4173"} <= dashboard_origins.compute_allowed_origins()

    given = tmp_path / "elsewhere.json"
    given.write_text(json.dumps({"ports": {"vite": 5311}}))
    monkeypatch.setenv("AF_DASHBOARD_RUNTIME_FILE", str(given))
    dashboard_origins.reset_cache()
    assert "http://localhost:5311" in dashboard_origins.compute_allowed_origins()


def test_a_refusal_names_what_was_refused_and_is_logged_once(caplog):
    for _ in range(2):
        reason = request_origin.refusal("POST", "localhost:1", "http://a.invalid\r\n" + "x" * 500, None,
                                        port=1, authorized=False)

    assert reason.startswith("origin http://a.invalidxxx") and "same port" in reason
    assert len(reason) < 400 and "\n" not in reason
    assert sum("a.invalid" in record.getMessage() for record in caplog.records) == 1


def test_the_log_stops_after_twenty_different_refusals(caplog):
    from fx_engine import dashboard_origins

    dashboard_origins.reset_cache()
    for number in range(30):
        dashboard_origins.log_rejected_origin(f"origin http://{number}.invalid", set())

    lines = [record.getMessage() for record in caplog.records]
    assert len(lines) == 21 and lines[-1] == "dashboard: more refused, not shown"
    assert lines[0].startswith("dashboard: refused origin http://0.invalid")
    assert len(dashboard_origins._warned_origins) == 20


def test_a_refused_local_page_is_told_which_file_names_the_ports(tmp_path):
    local = request_origin.refusal("POST", "localhost:1", "http://localhost:5173", None, port=1, authorized=False)
    foreign = request_origin.refusal("POST", "localhost:1", "http://a.invalid", None, port=1, authorized=False)

    assert str(tmp_path / "state" / "dashboard-runtime.json") in local
    assert str(tmp_path) not in foreign


def test_stopping_the_dashboard_removes_both_runtime_files(tmp_path):
    project, state = tmp_path / "project", tmp_path / "state"
    (project / ".autonomous-team").mkdir(parents=True)
    gone = 999999999  # above any process id
    written = json.dumps({"state_dir": str(state), "pids": dict.fromkeys(("api", "server", "sse", "vite"), gone),
                          "ports": {"api": 1, "rpc": 2, "sse": 3, "vite": 4}})
    files = [project / ".autonomous-team" / "dashboard-runtime.json", state / "dashboard-runtime.json"]
    for file in files:
        file.write_text(written)
    env = {k: v for k, v in os.environ.items() if not k.startswith("AF_") and k != "AUTONOMOUS_TEAM_STATE_DIR"}

    done = subprocess.run(["bash", "scripts/stop-dashboard.sh"], cwd=ROOT, capture_output=True, text=True,
                          timeout=60, env={**env, "FX_PROJECT_ROOT": str(project)})

    assert done.returncode == 0, done.stdout + done.stderr
    assert not any(file.exists() for file in files)


def test_the_event_server_checks_both():
    import importlib.util

    from aiohttp.test_utils import TestClient, TestServer

    spec = importlib.util.spec_from_file_location("event_server", ROOT / "dashboard" / "server.py")
    event_server = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(event_server)

    async def run():
        async with TestClient(TestServer(event_server._make_app(), host="127.0.0.1")) as client:
            answers = []
            for headers in ({}, {"Host": "site.invalid"}, {"Origin": ELSEWHERE}):
                async with client.get("/api/spawn-blocks", headers=headers) as response:
                    answers.append(response.status)
            return answers

    assert asyncio.run(run()) == [200, 403, 403]


def test_the_rpc_adapter_checks_both(monkeypatch):
    from fx_engine import server

    monkeypatch.setattr(server._HttpHandler, "_bearer_token", "")
    with serving(server._HttpHandler) as port:
        assert send(port, "POST", "/rpc", {"Host": "site.invalid"}, "{}") == 403
        assert send(port, "POST", "/rpc", {"Origin": ELSEWHERE}, "{}") == 403
        assert send(port, "POST", "/rpc", {"Origin": DEV}, "{}") != 403


def test_the_message_broker_checks_both():
    from fx_engine import a2a_broker

    with serving(a2a_broker.A2AHandler) as port:
        assert send(port, "GET", "/a2a/health", {"Host": "site.invalid"}) == 403
        assert send(port, "POST", "/a2a/register", {"Origin": ELSEWHERE}, "{}") == 403
        assert send(port, "GET", "/a2a/health") == 200


def test_the_sandbox_server_checks_both():
    from fx_engine import sandbox_server

    async def run():
        task = asyncio.ensure_future(sandbox_server._serve("127.0.0.1", port))
        await asyncio.sleep(0.3)
        try:
            return [await asyncio.to_thread(send, port, "GET", "/health", headers)
                    for headers in ({}, {"Host": "site.invalid"}, {"Origin": ELSEWHERE})]
        finally:
            task.cancel()

    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    assert asyncio.run(run()) == [200, 403, 403]


def test_the_asgi_app_checks_http_and_websocket():
    from starlette.testclient import TestClient
    from starlette.websockets import WebSocketDisconnect

    from fx_engine.asgi_app import app

    client = TestClient(app)
    assert client.get("/health", headers={"Host": "site.invalid"}).status_code == 403
    assert client.post("/control/set", headers={"Origin": ELSEWHERE}, content="{}").status_code == 403
    assert client.get("/health", headers={"Origin": DEV}).status_code == 200
    with pytest.raises(WebSocketDisconnect) as refused:
        with client.websocket_connect("/ws", headers={"Origin": ELSEWHERE}):
            pass
    assert refused.value.code == 4403


@pytest.mark.parametrize("command", [
    ["fx_engine/api.py", "--host", "0.0.0.0", "--port", "0"],
    ["fx_engine/sandbox_server.py", "--host", "0.0.0.0", "--port", "0"],
    ["dashboard/server.py", "--host", "0.0.0.0", "--port", "0"],
])
def test_another_address_without_a_key_does_not_start(command):
    run = subprocess.run([sys.executable, *command], cwd=ROOT, capture_output=True, text=True,
                         timeout=60, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))

    assert run.returncode != 0 and "not this machine only" in run.stderr, run.stderr


def test_the_broker_needs_a_chosen_token_for_another_address():
    from fx_engine import a2a_broker

    with pytest.raises(SystemExit, match="--admin-token"):
        a2a_broker.run_broker(host="0.0.0.0", port=0)


def test_the_default_address_is_this_machine():
    source = (ROOT / "fx_engine" / "api.py").read_text()
    assert '"--host", default="127.0.0.1"' in source
    assert request_origin.LOOPBACK_BINDS[0] == "127.0.0.1"
