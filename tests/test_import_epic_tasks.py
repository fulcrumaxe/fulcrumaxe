"""The `gh` arguments of GraphQLClient in scripts/import-epic-tasks.py.

The importer itself is tested with a fake client in
fx_engine/tests/test_import_epic_tasks.py; this file covers what that fake
replaces. `gh api graphql` has no dot notation for nested input objects
(`-f input.title=...`), so every value goes in as its own variable.
"""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

SCRIPT_PATH = Path(__file__).parent.parent / "scripts" / "import-epic-tasks.py"


@pytest.fixture(scope="module")
def mod():
    spec = importlib.util.spec_from_file_location("import_epic_tasks_client", SCRIPT_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fake_gh(*answers):
    """A subprocess.run that gives these (returncode, data or stderr) answers in turn."""
    calls, left = [], list(answers)

    def run(cmd, **kwargs):
        calls.append(list(cmd))
        code, what = left.pop(0)
        return MagicMock(returncode=code, stdout="" if code else json.dumps({"data": what}),
                         stderr=what if code else "")

    return run, calls


def fields(cmd):
    """The name=value pairs passed with -f."""
    return dict(cmd[i + 1].split("=", 1) for i, arg in enumerate(cmd) if arg == "-f")


REPO_ID = (0, {"repository": {"id": "R_1"}})
CATEGORIES = (0, {"repository": {"discussionCategories": {"nodes": [{"id": "C_1", "name": "General"}]}}})


def test_create_passes_each_value_as_its_own_variable(mod):
    run, calls = fake_gh(REPO_ID, CATEGORIES,
                         (0, {"createDiscussion": {"discussion": {"number": 42, "id": "D_42"}}}))
    with patch("subprocess.run", side_effect=run):
        made = mod.GraphQLClient("example-org/testproj").create_discussion("A title", "A body")
    assert made == (42, "D_42")
    sent = fields(calls[-1])
    assert (sent["repoId"], sent["catId"], sent["title"], sent["body"]) == ("R_1", "C_1", "A title", "A body")
    assert not any(arg.startswith("input.") for cmd in calls for arg in cmd)


@pytest.mark.parametrize("stderr, error", [
    ("403 secondary rate limit exceeded", "RateLimitError"),
    ("Some error", "RuntimeError"),
])
def test_a_failed_create_raises(mod, stderr, error):
    run, _ = fake_gh(REPO_ID, CATEGORIES, (1, stderr))
    with patch("subprocess.run", side_effect=run):
        with pytest.raises(getattr(mod, error, RuntimeError)):
            mod.GraphQLClient("example-org/testproj").create_discussion("A title", "A body")


def test_update_passes_the_id_and_body_as_variables(mod):
    run, calls = fake_gh((0, {"repository": {"discussion": {"id": "D_99", "body": "old"}}}),
                         (0, {"updateDiscussion": {"discussion": {"number": 99}}}))
    with patch("subprocess.run", side_effect=run):
        mod.GraphQLClient("example-org/testproj").update_discussion_body(99, "new body")
    sent = fields(calls[-1])
    assert (sent["discussionId"], sent["body"]) == ("D_99", "new body")
    assert not any(arg.startswith("input.") for cmd in calls for arg in cmd)
