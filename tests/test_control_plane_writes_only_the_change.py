"""set() and apply_mode() write what changed, not the defaults load() injects."""

from __future__ import annotations

import json
import logging

import pytest

from fx_engine.control_plane import ConfigUnreadable, ControlPlane

# Like an installed project's file: no 'version', no 'boss_github_username'.
FILE = {"repo": "owner/name", "gates": {"auto_merge": False},
        "policies": {"executor": {"max_concurrent": 2}}}


@pytest.fixture
def config(tmp_path):
    path = tmp_path / "config.json"
    path.write_text(json.dumps(FILE))
    return path


def loaded(path) -> ControlPlane:
    cp = ControlPlane(config_path=path)
    cp.load()
    return cp


def values(cp: ControlPlane) -> dict:
    return {k: v for k, v in cp._data.items() if k != "audit_log"}


def test_set_writes_the_key_and_the_audit_entry_only(config):
    before = values(loaded(config))

    loaded(config).set("gates.telemetry_report", True)

    after = json.loads(config.read_text())
    (entry,) = after.pop("audit_log")
    assert (entry["key"], entry["old_value"], entry["new_value"]) == ("gates.telemetry_report", False, True)
    assert after == {**FILE, "gates": {"auto_merge": False, "telemetry_report": True}}
    before["gates"]["telemetry_report"] = True
    assert values(loaded(config)) == before


def test_apply_mode_writes_only_what_the_preset_names(config):
    loaded(config).apply_mode("readonly")

    after = json.loads(config.read_text())
    assert after["repo"] == "owner/name"
    assert after["active_mode"] == "readonly"
    preset = ControlPlane(config_path=config).list_modes()["readonly"]
    assert set(after["gates"]) == {"auto_merge"} | set(preset.get("gates", {}))
    assert set(after["policies"]) == {"executor"} | set(preset.get("policies", {}))
    assert "dials" not in after


def test_two_writers_do_not_lose_each_others_change(config):
    first, second = loaded(config), loaded(config)

    first.set("gates.security_review", False)
    second.set("policies.executor.max_concurrent", 1)

    after = json.loads(config.read_text())
    assert after["gates"]["security_review"] is False
    assert after["policies"]["executor"]["max_concurrent"] == 1
    assert len(after["audit_log"]) == 2


def test_a_file_that_does_not_parse_is_not_overwritten(config):
    cp = loaded(config)
    config.write_text('{"gates": ')

    with pytest.raises(ConfigUnreadable):
        cp.set("gates.auto_merge", True)

    assert config.read_text() == '{"gates": '


def test_set_does_not_warn_about_what_was_already_missing(config, caplog):
    with caplog.at_level(logging.WARNING):
        loaded(config).set("gates.telemetry_report", True)

    assert "config validation" not in caplog.text
