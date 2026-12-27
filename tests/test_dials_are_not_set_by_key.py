"""A plain set never changes a dial, and the interview does not loosen a default."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
from pathlib import Path

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from fx_engine import control_plane

REPO = Path(__file__).resolve().parent.parent

_spec = importlib.util.spec_from_file_location("interview_generate", REPO / "scripts/coldstart-interview/generate.py")
generate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(generate)


@pytest.fixture
def config(tmp_path, monkeypatch):
    path = tmp_path / "config.json"
    path.write_text("{}\n")
    monkeypatch.setenv("AF_CONTROL_PLANE_CONFIG", str(path))
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path / "state"))
    return path


def cli(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, "fx_engine/control_plane.py", *args],
                          cwd=REPO, capture_output=True, text=True, timeout=60)


def real_level() -> str:
    proc = cli("get", "dials.agent.spawn.level")
    assert proc.returncode == 0, proc.stderr
    return proc.stdout.strip()


@pytest.mark.parametrize("key", ["dials.agent.spawn.level", "dials.agent.spawn", "dials"])
def test_set_of_a_dial_key_writes_nothing(config, key):
    before = real_level()

    proc = cli("set", key, "2")

    assert proc.returncode != 0
    assert "dial tile" in proc.stderr and proc.stderr.count("\n") == 1
    assert config.read_text() == "{}\n"
    assert real_level() == before


def test_a_leftover_nested_key_is_not_what_get_shows(config):
    before = real_level()
    config.write_text(json.dumps({"dials": {"agent": {"spawn": {"level": 1}}}}))

    assert real_level() == before


def test_control_set_route_refuses_a_dial_key(config):
    from fx_engine.deps.auth import require_auth
    from fx_engine.routers import ops_control

    app = FastAPI()
    app.include_router(ops_control.router)
    app.dependency_overrides[require_auth] = lambda: None
    for route in ops_control.router.routes:
        for dep in route.dependant.dependencies:
            app.dependency_overrides[dep.call] = lambda: None
    before = real_level()

    answer = TestClient(app).post("/control/set", json={"key": "dials.agent.spawn.level", "value": 5})

    assert answer.status_code == 400
    assert "dial tile" in answer.json()["detail"]
    assert config.read_text() == "{}\n"
    assert real_level() == before


def test_a_config_that_does_not_parse_is_one_line_naming_it(config):
    config.write_text('{"gates": ')

    proc = cli("set", "gates.auto_merge", "false")

    assert proc.returncode != 0
    assert str(config) in proc.stderr and "Traceback" not in proc.stderr
    assert config.read_text() == '{"gates": '


def answers(**looser) -> dict:
    return {"boss_github_username": "", **looser}


def test_the_interview_defaults_match_the_engine():
    dials = {d["class_name"]: d["level"] for d in control_plane._DEFAULT_DIALS}
    for key, value in generate.BUILTIN_DEFAULTS.items():
        section, name = key.split(".", 1)
        # a gate with no default is off (control_plane.gate_enabled)
        engine = control_plane._DEFAULT_GATES.get(name, False) if section == "gates" else dials[name]
        assert value == engine, key


LOOSER = {"gates": {"security_review": False},
          "dials": {"agent.spawn": {"level": 5, "ceiling": 5, "directives": []}}}


def test_an_absent_key_in_a_config_in_use_is_compared_with_the_default():
    merged, written, kept = generate.merge_config({"gates": {"auto_merge": False}}, LOOSER)

    assert merged["gates"] == {"auto_merge": False} and "dials" not in merged
    assert written == []
    assert kept == [("gates.security_review", True, False)]


def test_the_persons_own_yes_still_writes_it():
    merged, _, _ = generate.merge_config({"audit_log": []}, LOOSER, allow={"gates.security_review"})

    assert merged["gates"] == {"security_review": False}


def test_a_fresh_config_takes_the_answers():
    merged, _, kept = generate.merge_config({"repo": "owner/name"}, LOOSER)

    assert merged["gates"] == {"security_review": False} and kept == []
    # a higher dial is not applied, so it is not written either
    assert "dials" not in merged


def test_the_installed_config_takes_a_lower_dial_answer():
    installed = {"repo": "owner/name", "gates": {"security_review": True}}
    lower = {"agent.spawn": {"level": 2, "ceiling": 5, "directives": []}}

    merged, _, kept = generate.merge_config(installed, {"dials": lower})

    assert merged["dials"]["agent.spawn"]["level"] == 2 and kept == []
