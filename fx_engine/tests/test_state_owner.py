"""Whose state folder is this (fx_engine/state_owner.py). The installed cases are in tests/test_day_walk.sh."""

from __future__ import annotations

import json
import os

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
