"""Whose state folder is this (fx_engine/state_owner.py). The installed cases are in tests/test_day_walk.sh."""

from __future__ import annotations

import json
import os
import shlex
import subprocess

import pytest

from fx_engine import state_owner


def _project(tmp_path, name, repo="acme/widget"):
    project = tmp_path / name
    (project / ".autonomous-team").mkdir(parents=True)
    (project / ".autonomous-team" / "project.json").write_text(json.dumps({"repo": repo}))
    return str(project)


def _records(tmp_path, repo=None):
    state = tmp_path / "state"
    state.mkdir()
    (state / "audit.jsonl").write_text("records\n")
    if repo:
        (state / "project.json").write_text(json.dumps({"repo": repo}))
    return state


def _snapshot(state):
    return {p.name: p.read_bytes() for p in state.iterdir()}


def test_an_empty_or_missing_folder_is_marked_on_first_use(tmp_path):
    project = _project(tmp_path, "a")
    state = tmp_path / "state"
    assert state_owner.mark(str(state), project) is None
    assert (state / "owner-project").read_text().strip() == os.path.realpath(project)
    assert "belongs to" in state_owner.mark(str(state), _project(tmp_path, "b"))


@pytest.mark.parametrize("theirs,refused", [("other/team", "holds the records of other/team"),
                                            (None, "does not say whose")])
def test_unmarked_records_that_are_not_shown_to_be_ours_stay_untouched(tmp_path, theirs, refused):
    state = _records(tmp_path, theirs)
    before = _snapshot(state)
    assert refused in state_owner.mark(str(state), _project(tmp_path, "a"))
    assert _snapshot(state) == before


def test_unmarked_records_of_the_same_repository_take_the_claim_command(tmp_path):
    # A copy of a running project names the same repository, so that is no proof.
    state = _records(tmp_path, "Acme/Widget")
    project = _project(tmp_path, "a")
    assert state_owner.problem(str(state), project) is None  # an engine at the root: as before
    os.makedirs(os.path.join(project, ".fulcrumaxe", "engine"))
    before = _snapshot(state)
    assert "state_owner.py claim" in state_owner.mark(str(state), project)
    assert _snapshot(state) == before
    assert state_owner.claim(str(state), project) is None
    assert state_owner.mark(str(state), project) is None


def test_the_printed_claim_command_works_with_spaces_and_says_who_wrote_the_records(tmp_path):
    base = tmp_path / "my projects"
    base.mkdir()
    state, project = _records(base, "acme/widget"), _project(base, "a b")
    os.makedirs(os.path.join(project, ".fulcrumaxe", "engine"))
    (state / "loop-snapshot.json").write_text(json.dumps({"w": f"{base}/old/.fulcrumaxe/engine/x failed"}))
    found = state_owner.check(str(state), project)
    assert f"written from {os.path.realpath(base)}/old" in found
    argv = shlex.split(found.split("run: ", 1)[1])
    assert argv[:4] == ["cd", os.path.realpath(project), "&&", "python3"] and argv[4].endswith("state_owner.py")
    assert argv[5:] == ["claim", "--here", os.path.realpath(state)]
    assert "A person decides this" in found and "no agent or script" in found


def test_an_existing_project_with_a_space_in_its_path_keeps_its_records(tmp_path):
    state = _records(tmp_path, "acme/widget")
    original, copy = _project(tmp_path, "my original"), _project(tmp_path, "copy")
    (state / "loop-snapshot.json").write_text(json.dumps({"w": f"run /bin/bash {original}/.fulcrumaxe/engine/x"}))
    assert "which exists" in state_owner.claim(str(state), copy)


def _coldstart_records(state, project):
    lib = os.path.join(os.path.dirname(state_owner.__file__), "..", "scripts", "lib", "coldstart-state-root.sh")
    done = subprocess.run(["bash", "-c", 'source "$1" && coldstart_state_dir_claim "$2" "$3"', "-", lib, str(state), project],
                          capture_output=True, text=True, check=True)
    return done.stdout


@pytest.mark.parametrize("how", ["coldstart", "layout-1 start", "layout-2 start"])
@pytest.mark.parametrize("records", [False, True])
def test_only_a_folder_without_records_is_recorded_by_itself(tmp_path, monkeypatch, capsys, how, records):
    state, project = tmp_path / "state", _project(tmp_path, "a")
    (state / "blackboard").mkdir(parents=True)   # a folder something made shortly before
    if records:
        (state / "blackboard" / "row").write_text("records\n")
        (state / "project.json").write_text(json.dumps({"repo": "acme/widget"}))
    if how == "coldstart":
        said = _coldstart_records(state, project)
    else:
        monkeypatch.setattr(state_owner.state_dir_config, "installed_in_project", lambda: how == "layout-2 start")
        monkeypatch.setattr(state_owner, "_this_project", lambda: os.path.realpath(project))
        if how == "layout-2 start":
            os.makedirs(os.path.join(project, ".fulcrumaxe", "engine"))
        assert state_owner.main(["mark", str(state)]) == (1 if records and how == "layout-2 start" else 0)
        said = "".join(capsys.readouterr())
    if records:
        assert not (state / "owner-project").exists()
        assert "claim --here" in said
    else:
        assert (state / "owner-project").read_text().strip() == os.path.realpath(project)


def test_claim_here_takes_only_the_project_that_uses_the_folder(tmp_path, monkeypatch, capsys):
    state = _records(tmp_path, "acme/widget")
    mine, other = _project(tmp_path, "mine"), _project(tmp_path, "other")
    with open(os.path.join(mine, ".autonomous-team", "project.json"), "w") as f:
        json.dump({"repo": "acme/widget", "state_dir": str(state)}, f)
    monkeypatch.chdir(other)
    assert state_owner.main(["claim", "--here", str(state)]) == 1
    assert not (state / "owner-project").exists()
    monkeypatch.chdir(mine)
    capsys.readouterr()
    assert state_owner.main(["claim", "--here", str(state)]) == 0
    assert f"recording {os.path.realpath(mine)} as the owner" in capsys.readouterr().out
    assert (state / "owner-project").read_text().strip() == os.path.realpath(mine)


def test_a_second_project_is_given_no_way_to_take_the_folder(tmp_path):
    state = _records(tmp_path, "acme/widget")
    assert state_owner.claim(str(state), _project(tmp_path, "first")) is None
    found = state_owner.problem(str(state), _project(tmp_path, "second"))
    assert "a person has to decide" in found
    assert "delete" not in found and "state_owner.py" not in found


@pytest.mark.parametrize("before", ["/usr/bin/env PYTHONPATH=", "/usr/bin/x --dir=", "/a/log 2>>",
                                    "/bin/cat >", "/bin/sh (", "run /bin/bash "])
def test_a_project_named_after_another_path_on_the_line_is_still_seen(tmp_path, before):
    state = _records(tmp_path, "acme/widget")
    original, copy = _project(tmp_path, "original"), _project(tmp_path, "copy")
    (state / "loop-snapshot.json").write_text(json.dumps({"w": f"{before}{original}/.autonomous-team/lib failed"}))
    assert "which exists" in state_owner.claim(str(state), copy)


def test_a_copy_is_not_told_to_coldstart_with_the_originals_name(tmp_path):
    state = tmp_path / ".widget-state"
    original, copy = _project(tmp_path, "original"), _project(tmp_path, "copy")
    assert state_owner.mark(str(state), original) is None
    os.makedirs(os.path.join(copy, ".fulcrumaxe", "engine"))
    (tmp_path / "copy" / ".autonomous-team" / "project.json").write_text(json.dumps({"state_dir": str(state)}))
    found = state_owner._already_uses(str(tmp_path / "other"), copy)
    assert "belongs to" in found and "--name" not in found


def test_claim_takes_a_moved_project_but_never_one_that_exists(tmp_path):
    state = _records(tmp_path, "other/team")
    owner = _project(tmp_path, "owner")
    (state / "owner-project").write_text(owner + "\n")
    before = _snapshot(state)
    other = _project(tmp_path, "a")
    assert "which exists" in state_owner.claim(str(state), other)
    assert _snapshot(state) == before
    os.rename(owner, tmp_path / "moved")
    assert "no longer exists" in state_owner.problem(str(state), other)
    assert state_owner.claim(str(state), str(tmp_path / "moved")) is None
    assert state_owner.problem(str(state), str(tmp_path / "moved")) is None


def test_links_are_resolved_before_comparing(tmp_path):
    project = _project(tmp_path, "a")
    state = tmp_path / "state"
    state_owner.mark(str(state), project)
    os.symlink(project, tmp_path / "link")
    assert state_owner.problem(str(state), str(tmp_path / "link")) is None
    os.symlink(state, tmp_path / "state-link")
    assert "belongs to" in state_owner.problem(str(tmp_path / "state-link"), _project(tmp_path, "b"))


def test_claim_refuses_records_that_name_another_existing_project(tmp_path):
    state = _records(tmp_path, "acme/widget")
    original, copy = _project(tmp_path, "original"), _project(tmp_path, "copy")
    os.makedirs(os.path.join(copy, ".fulcrumaxe", "engine"))
    (state / "loop-snapshot.json").write_text(json.dumps({"warnings": [f"{original}/.fulcrumaxe/engine/x failed"]}))
    assert "no owner yet" in state_owner.check(str(state), copy)
    assert "which exists" in state_owner.claim(str(state), copy)
    assert not (state / "owner-project").exists()
    assert state_owner.claim(str(state), original) is None


def test_only_coldstarts_links_into_the_projects_own_folder_are_its_own(tmp_path):
    state = tmp_path / "state"
    state.mkdir()
    project = tmp_path / "a"
    _project(tmp_path, "a")
    team = project / ".autonomous-team"
    (team / "project.json").write_text(json.dumps({"state_dir": str(state)}))
    (team / "state.db").symlink_to(state / "state.db")
    (team / "stats.duckdb").symlink_to(tmp_path / "other" / "stats.duckdb")  # another folder
    (team / "notes").symlink_to(state / "notes")  # not a link coldstart makes
    # No owner recorded: a copy of a project reads the same, so nothing is kept.
    assert state_owner.own_links(str(project)) == []
    (state / "owner-project").write_text(os.path.realpath(project) + "\n")
    assert state_owner.own_links(str(project)) == [".autonomous-team/state.db"]
    # Written by hand with a slash or "/./" on the end: the same project.
    (state / "owner-project").write_text(os.path.realpath(project) + "/./\n")
    assert state_owner.own_links(str(project)) == [".autonomous-team/state.db"]
    # A copy of the project: the folder is recorded for the original, which exists.
    (state / "owner-project").write_text(_project(tmp_path, "original") + "\n")
    assert state_owner.own_links(str(project)) == []


def test_checking_a_folder_records_nothing(tmp_path):
    state = tmp_path / "state"
    assert state_owner.check(str(state), _project(tmp_path, "a")) is None
    assert not state.exists()


def test_an_installers_folder_is_never_recorded_and_a_gone_one_takes_the_claim_command(tmp_path):
    stage = _project(tmp_path, "fx-install-stage.abc123")
    state = tmp_path / "state"
    assert state_owner.mark(str(state), stage) is None
    assert not (state / "owner-project").exists()
    (tmp_path / "kept").mkdir()
    records = _records(tmp_path / "kept", "acme/widget")
    (records / "owner-project").write_text(str(tmp_path / "gone" / "fx-install-stage.x" / "tree") + "\n")
    found = state_owner.check(str(records), _project(tmp_path, "real"))
    assert "installer's temporary folder" in found and "state_owner.py claim" in found
    assert "not claimed" in state_owner.claim(str(records), _project(tmp_path, "other", "other/team"))
    assert state_owner.claim(str(records), str(tmp_path / "real")) is None
