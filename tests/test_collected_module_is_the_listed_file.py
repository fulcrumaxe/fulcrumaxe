"""The guard in the root conftest.py: a test file must not run another file's module."""

from __future__ import annotations

import importlib.util
import os
import shutil
from pathlib import Path
from types import SimpleNamespace

import pytest

ROOT = Path(__file__).resolve().parent.parent


@pytest.fixture(scope="module")
def guard():
    spec = importlib.util.spec_from_file_location("root_conftest_under_test", ROOT / "conftest.py")
    module = importlib.util.module_from_spec(spec)
    # Loading it runs its setup again, which gives the whole run another HOME:
    # put the environment back and drop the folder it made.
    before = dict(os.environ)
    try:
        spec.loader.exec_module(module)
    finally:
        os.environ.clear()
        os.environ.update(before)
        shutil.rmtree(getattr(module, "_HOME", ""), ignore_errors=True)
    return module.pytest_collection_modifyitems


def test_loading_the_guard_leaves_the_environment_alone(request):
    before = dict(os.environ)
    request.getfixturevalue("guard")
    assert dict(os.environ) == before


def item(listed: str, loaded: str):
    class Module:  # hashable, as pytest's is
        path, obj = Path(listed), SimpleNamespace(__file__=loaded)

    module = Module()
    return SimpleNamespace(getparent=lambda kind: module)


def test_the_listed_file_passes(guard):
    guard([item("/x/tests/test_a.py", "/x/tests/test_a.py")])


def test_another_files_module_is_refused(guard):
    with pytest.raises(pytest.UsageError, match="two files share one module name"):
        guard([item("/x/fx_engine/tests/test_a.py", "/x/tests/test_a.py")])
