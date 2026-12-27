"""The interview's dial answers reach the spawn check, and can only lower it."""

import fcntl
import importlib.util
import json
import os
import shlex
import subprocess
from datetime import datetime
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
    assert "stays" not in capsys.readouterr().out


def test_an_answer_above_the_default_is_not_applied(capsys):
    apply_dials.apply({"agent.spawn": 5}, ["agent.spawn"])

    out = capsys.readouterr().out
    assert level() == 4 and config_after(5) is None
    assert "The level in use stays: agent.spawn 4 (you answered 5)" in out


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


OPERATOR = {"kind": "system", "reason": "test"}


@pytest.fixture
def operator(tmp_path, monkeypatch):
    """set_dial as an operator, and a clock the test moves past the raises."""
    (tmp_path / "state").mkdir(exist_ok=True)
    (tmp_path / "state" / "dial-directive-allowlist.json").write_text(json.dumps([OPERATOR]))
    clock = ["2030-01-01T00:00:00+00:00"]
    monkeypatch.setattr(dial_registry, "_is_expired", lambda end: end is not None and end <= clock[0])

    def operator_sets(name, value, day=None):
        dial_registry.set_dial(name, value, ttl=day and f"2030-01-{day:02d}T00:00:00+00:00", source=OPERATOR)

    operator_sets.to_day = lambda day: clock.__setitem__(0, f"2030-01-{day:02d}T00:00:00+00:00")
    return operator_sets


def used(name):
    return apply_dials.in_use(dial_registry.check, name)


def registry_text():
    return dial_registry._registry_path().read_text()


@pytest.mark.parametrize("name,levels,answer", [
    ("merge.fast-path", [5], 4),
    ("intent.generate", [4], 1),
    ("agent.spawn", [1, 4], 3),  # below the default for longer, raised on top for a while
])
def test_nothing_changes_while_a_temporary_level_runs(operator, tmp_path, capsys, name, levels, answer):
    for value, day in zip(levels, (20, 10) if len(levels) > 1 else (10,)):
        operator(name, value, day=day)
    before = registry_text()

    qid = next(q for q, dial in generate.AUTONOMY_QUESTION_TO_DIAL.items() if dial == name)
    path = tmp_path / "answers.json"
    path.write_text(json.dumps({"topics": {"autonomy": {qid: str(answer)},
                                           "identity": {"boss_github_username": "octo-person"}}}))
    assert generate.main(["--answers", str(path), "--out", str(tmp_path / "out"), "--apply-dials"]) == 0

    end = datetime.fromisoformat(f"2030-01-{20 if len(levels) > 1 else 10}T00:00:00+00:00")
    out = capsys.readouterr().out
    assert f"{name}: a temporary level runs until {end.astimezone():%Y-%m-%d %H:%M %Z}, so nothing was changed" in out
    assert "Changing a dial yourself" in out
    assert registry_text() == before
    assert name not in json.loads((tmp_path / "out" / "config.json").read_text()).get("dials", {})
    row = json.loads(dial_registry._audit_path().read_text().splitlines()[-1])
    assert (row["kind"], row["reason"]) == ("dial_directive_rejected", "temporary_level_running")


def test_each_temporary_level_ends_as_it_would_have(operator):
    operator("agent.spawn", 1, day=20)
    operator("agent.spawn", 4, day=10)

    apply_dials.apply({"agent.spawn": 3}, ["agent.spawn"])

    for day, expected in ((5, 4), (11, 1), (21, 4)):
        operator.to_day(day)
        assert used("agent.spawn") == expected


@pytest.mark.parametrize("trouble", ["held", "fifo", "folder", "link", "read-only", "read-only, no lock file"])
def test_check_needs_no_lock_and_no_writer_hangs(operator, monkeypatch, tmp_path, trouble):
    monkeypatch.setattr(dial_registry, "LOCK_WAIT_SECONDS", 0.2)
    operator("agent.spawn", 5, day=10)
    operator.to_day(11)  # one expired entry is waiting to be tidied
    before = registry_text()
    state = tmp_path / "state"
    lock = state / "dial-registry.lock"
    holder = None
    if trouble == "held":
        holder = lock.open("a")
        fcntl.flock(holder, fcntl.LOCK_EX)
    elif trouble == "read-only":
        state.chmod(0o500)
    else:
        lock.unlink()
        if trouble == "fifo":
            os.mkfifo(lock)
        elif trouble == "folder":
            lock.mkdir()
        elif trouble == "link":
            lock.symlink_to(tmp_path / "elsewhere")
        else:
            state.chmod(0o500)
    try:
        assert dial_registry.check("agent.spawn", 4)[0] and not dial_registry.check("agent.spawn", 5)[0]
        assert used("agent.spawn") == 4
        with pytest.raises(OSError):
            dial_registry.lower_dial_from_interview("agent.spawn", 2)
        assert registry_text() == before and not (tmp_path / "elsewhere").exists()
    finally:
        state.chmod(0o700)
        if holder:
            holder.close()


@pytest.mark.parametrize("name,answer,reason", [
    ("deps.bump", 1, "not_an_interview_class"),
    ("no.such", 1, "not_an_interview_class"),
    ("agent.spawn", 5, "not_a_lower_level"),
])
def test_a_refused_call_leaves_an_audit_row(name, answer, reason):
    with pytest.raises(ValueError):
        dial_registry.lower_dial_from_interview(name, answer)

    row = json.loads(dial_registry._audit_path().read_text().splitlines()[-1])
    assert (row["kind"], row["reason"], row["source"]) == ("dial_directive_rejected", reason, {"kind": "interview"})


def test_the_interview_dials_are_the_ones_it_asks_about():
    assert dial_registry.INTERVIEW_DIAL_CLASSES == set(generate.AUTONOMY_QUESTION_TO_DIAL.values())


def test_an_audit_that_cannot_be_written_is_said_as_it_is(monkeypatch, capsys):
    def refuse(_row):
        raise OSError("disk full")

    monkeypatch.setattr(dial_registry, "_append_audit", refuse)
    apply_dials.apply({"agent.spawn": 2}, ["agent.spawn"])

    err = capsys.readouterr().err
    assert level() == 2 and "agent.spawn is now at 2" in err and "NOT lowered" not in err


def day_line(tmp_path, dials):
    spec = importlib.util.spec_from_file_location("day", ROOT / "scripts" / "lib" / "dial_config_line.py")
    day = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(day)
    (tmp_path / "config.json").write_text(json.dumps({"dials": dials}))
    return day.line(tmp_path / "config.json")


def test_the_start_of_the_day_is_quiet_after_a_later_change(operator, tmp_path):
    dial_registry.lower_dial_from_interview("agent.spawn", 2)
    operator("agent.spawn", 4)

    assert day_line(tmp_path, {"agent.spawn": {"level": 2}}) == ""


def answers(tmp_path, spawn, login="octo-person"):
    topics = {"autonomy": {"agent_spawn_level": spawn}, "identity": {"boss_github_username": login}}
    path = tmp_path / "answers.json"
    path.write_text(json.dumps({"topics": topics}))
    return path


def test_a_second_run_does_not_write_a_level_above_the_one_in_use(tmp_path, capsys):
    dial_registry.lower_dial_from_interview("agent.spawn", 2)

    assert generate.main(["--answers", str(answers(tmp_path, "3")), "--out", str(tmp_path / "out"),
                          "--apply-dials"]) == 0

    out = capsys.readouterr().out
    assert "dials.agent.spawn" not in out and "The level in use stays: agent.spawn 2 (you answered 3)" in out
    assert "agent.spawn" not in json.loads((tmp_path / "out" / "config.json").read_text()).get("dials", {})


def flow(tmp_path, script):
    """Run *script* with the coldstart flow loaded and a state folder whose path has a space."""
    env = {"PATH": os.environ["PATH"], "HOME": str(tmp_path / "home"), "PYTHONDONTWRITEBYTECODE": "1",
           "AUTONOMOUS_TEAM_STATE_DIR": str(tmp_path / "a state")}
    return subprocess.run(["bash", "-c", f"source scripts/lib/coldstart-halt-flow.sh; {script}"],
                          cwd=ROOT, env=env, capture_output=True, text=True, timeout=60)


def test_the_printed_command_changes_this_projects_dials_from_a_new_shell(tmp_path):
    repo = tmp_path / "my project"
    session = tmp_path / "a state" / "coldstart" / "cs-1"
    session.mkdir(parents=True)
    answers(session, "2")
    printed = flow(tmp_path, f"_coldstart_halt_interview_handoff proj cs-1 {shlex.quote(str(repo))}").stdout
    command = next(line.strip() for line in printed.splitlines() if line.strip().endswith("--apply-dials"))

    clean = {"PATH": os.environ["PATH"], "HOME": str(tmp_path / "home"), "PYTHONDONTWRITEBYTECODE": "1"}
    done = subprocess.run(["bash", "-c", command], cwd=tmp_path, env=clean, capture_output=True, text=True, timeout=60)

    assert done.returncode == 0, done.stderr
    assert [str(p.relative_to(tmp_path)) for p in tmp_path.rglob("dial-registry.json")] == ["a state/dial-registry.json"]
    assert json.loads((tmp_path / "a state" / "dial-registry.json").read_text())["agent.spawn"]["level"] == 2


def test_the_hint_after_a_refused_apply_names_the_state_folder(tmp_path):
    repo = tmp_path / "my project"
    (repo / ".autonomous-team").mkdir(parents=True)
    session = tmp_path / "a state" / "coldstart" / "cs-1"
    session.mkdir(parents=True)
    answers(session, "2", login="")

    done = flow(tmp_path, f"_coldstart_halt_apply {shlex.quote(str(repo))} cs-1")

    command = next(line.strip() for line in done.stderr.splitlines() if line.strip().endswith("--apply-dials"))
    assert shlex.split(command)[0] == f"AUTONOMOUS_TEAM_STATE_DIR={tmp_path / 'a state'}"
