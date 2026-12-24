"""
Tests for fx_engine/discussion_cache.py repo resolution: the slug comes from the
project's own files only.

Run with:
    python -m pytest fx_engine/test_discussion_cache.py -v
"""
from __future__ import annotations

import sys
from pathlib import Path

_REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_REPO_ROOT))

from fx_engine import discussion_cache as dc  # noqa: E402


def _project(tmp_path: Path, monkeypatch, **files: str) -> None:
    (tmp_path / ".autonomous-team").mkdir()
    for name, content in files.items():
        (tmp_path / ".autonomous-team" / f"{name}.json").write_text(content)
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO_ROOT", str(tmp_path))
    monkeypatch.setenv("AUTONOMOUS_TEAM_REPO", "environment/must-not-win")


def test_discussion_repo_wins_over_repo(tmp_path, monkeypatch):
    _project(tmp_path, monkeypatch, config='{"repo": "a/code"}', project='{"discussion_repo": "a/talk"}')
    assert dc._discussion_repo() == "a/talk"


def test_no_file_no_repo(tmp_path, monkeypatch, capsys):
    _project(tmp_path, monkeypatch)
    assert dc._discussion_repo() is None
    assert "No Discussions are read" in capsys.readouterr().err


def test_an_unreadable_file_refuses_even_if_the_other_names_a_repo(tmp_path, monkeypatch, capsys):
    _project(tmp_path, monkeypatch, config="[", project='{"repo": "a/code"}')
    assert dc._discussion_repo() is None
    assert "Repair it" in capsys.readouterr().err


def test_something_that_is_not_a_slug_never_reaches_the_query(tmp_path, monkeypatch):
    _project(tmp_path, monkeypatch, config='{"repo": "a/b\\") { viewer { login } } #"}')
    assert dc._discussion_repo() is None
