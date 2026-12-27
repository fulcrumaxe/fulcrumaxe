"""The interview's dial answers reach the spawn check, and can only lower it."""

import importlib.util
import json
from pathlib import Path

import pytest

from fx_engine import dial_registry

ROOT = Path(__file__).resolve().parent.parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / "coldstart-interview" / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


generate = load("generate")
apply_dials = load("apply_dials")


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path / "state"))


def level():
    return apply_dials.in_use(dial_registry.check, "agent.spawn")


def config_after(answer):
    dials = {"agent.spawn": {"level": answer, "ceiling": 5, "directives": []}}
    merged, _, kept = generate.merge_config({"repo": "o/n", "gates": {}}, {"dials": dials})
    assert kept == []
    return merged.get("dials", {}).get("agent.spawn", {}).get("level")


def test_an_answer_below_the_default_is_applied_and_noted(capsys):
    apply_dials.apply({"agent.spawn": 2}, ["agent.spawn"])

    assert level() == 2 and config_after(2) == 2
    assert "spawn check uses: agent.spawn 2" in capsys.readouterr().out


def test_an_answer_equal_to_the_default_changes_nothing(capsys):
    apply_dials.apply({"agent.spawn": 4}, ["agent.spawn"])

    assert level() == 4 and config_after(4) is None
    assert "Not raised" not in capsys.readouterr().out


def test_an_answer_above_the_default_is_not_applied(capsys):
    apply_dials.apply({"agent.spawn": 5}, ["agent.spawn"])

    out = capsys.readouterr().out
    assert level() == 4 and config_after(5) is None
    assert "Not raised: agent.spawn (you answered 5)" in out and "agent.spawn 4" in out


def test_the_registry_function_only_lowers():
    for refused in (4, 5, 0):
        with pytest.raises(ValueError):
            dial_registry.lower_dial_from_interview("agent.spawn", refused)

    dial_registry.lower_dial_from_interview("agent.spawn", 3)

    entry = {d["class"]: d for d in dial_registry.list_directives()}["agent.spawn"]
    assert [d["source"] for d in entry["directives"]] == [{"kind": "interview"}]
    row = json.loads(dial_registry._audit_path().read_text().splitlines()[-1])
    assert row["source"] == {"kind": "interview"} and (row["prev_level"], row["new_level"]) == (4, 3)


def test_a_failed_registry_step_is_said(monkeypatch, capsys):
    def refuse(*_args):
        raise OSError("read-only")

    monkeypatch.setattr(dial_registry, "lower_dial_from_interview", refuse)
    apply_dials.apply({"agent.spawn": 2}, ["agent.spawn"])

    out, err = capsys.readouterr()
    assert "agent.spawn was NOT lowered to 2" in err and "agent.spawn 4" in out


def test_the_start_of_the_day_names_a_chosen_level_that_is_not_in_use(tmp_path):
    spec = importlib.util.spec_from_file_location("day", ROOT / "scripts" / "lib" / "dial_config_line.py")
    day = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(day)
    config = tmp_path / "config.json"

    def says(dials):
        config.write_text(json.dumps({"dials": dials}))
        return day.line(config)

    assert "agent.spawn 2 (in use: 4)" in says({"agent.spawn": {"level": 2}})
    assert says({"agent.spawn": {"level": 4}, "merge.fast-path": {"level": 5}}) == ""
    dial_registry.lower_dial_from_interview("agent.spawn", 2)
    assert says({"agent.spawn": {"level": 2}}) == ""  # in use
    assert says({"agent.spawn": {"level": 3}}) == ""  # the config allows more than is used
    assert day.line(tmp_path / "none.json") == ""


def test_the_steps_in_the_readme_change_a_dial(tmp_path):
    state_dir = tmp_path / "state"
    state_dir.mkdir()
    source = {"kind": "system", "reason": "cli"}
    dial_registry.lower_dial_from_interview("agent.spawn", 2)
    (state_dir / "dial-directive-allowlist.json").write_text(json.dumps([source]))

    assert dial_registry.main(["set", "agent.spawn", "4", "--source", json.dumps(source)]) == 0

    assert level() == 4


@pytest.mark.parametrize("existing", [
    {"repo": "o/n", "policies": {"executor": {"max_retries": 1}}},
    {"repo": "o/n", "settings": {}},
])
def test_a_config_with_more_than_the_identity_keys_is_not_fresh(existing):
    merged, _, kept = generate.merge_config(existing, {"gates": {"security_review": False}})

    assert "security_review" not in merged["gates"]
    assert kept == [("gates.security_review", True, False)]


def test_an_entry_without_a_level_is_not_raised():
    existing = {"repo": "o/n", "dials": {"agent.spawn": {"ceiling": 5}}}
    answer = {"agent.spawn": {"level": 5, "ceiling": 5, "directives": []}}

    merged, written, _ = generate.merge_config(existing, {"dials": answer})

    assert merged["dials"] == existing["dials"] and written == []
