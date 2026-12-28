"""Which test files belong to a changed Python file (Gate 1's targeted run)."""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "lib"))

import gate1_tests_for as finder  # noqa: E402


def _tree(tmp_path: Path, files: dict[str, str]) -> Path:
    for name, text in files.items():
        (tmp_path / name).parent.mkdir(parents=True, exist_ok=True)
        (tmp_path / name).write_text(text, encoding="utf-8")
    subprocess.run(["git", "init", "-q", str(tmp_path)], check=True)
    subprocess.run(["git", "-C", str(tmp_path), "add", "-A"], check=True)
    return tmp_path


@pytest.mark.parametrize("text", [
    "import thing\n",
    "import os, thing as t\n",
    "from thing import x\n",
    "from scripts.lib.thing import x\n",
    "from lib import (\n    other,\n    thing,\n)\n",
    'P = ROOT / "scripts" / "lib" / "thing.py"\n',
    'mod = importlib.import_module("thing")\n',
])
def test_a_test_that_imports_or_names_the_module_belongs_to_it(tmp_path, text):
    tree = _tree(tmp_path, {"tests/test_a.py": text})
    assert finder.tests_for(tree, "scripts/lib/thing.py") == ["tests/test_a.py"]


def test_the_name_of_the_test_file_is_enough_and_other_files_do_not_count(tmp_path):
    tree = _tree(tmp_path, {
        "scripts/tests/test_two_words.py": "",
        "tests/test_near.py": "from two_words_more import x\n# two words\nimport other_two_words\n",
        "tests/helper.py": "import two_words\n",
        "tests/fixtures/test_sample.py": "import two_words\n",
    })
    assert finder.tests_for(tree, "scripts/ci/two-words.py") == ["scripts/tests/test_two_words.py"]


@pytest.mark.parametrize("changed, out", [
    (["hooks/sandbox.py"], True),
    (["hooks/sandbox.py", "loop-bootstrap/migrate_layout.py"], False),
    (["hooks/sandbox.py", "loop-bootstrap/bootstrap.sh"], False),
    (["hooks/sandbox.py", "scripts/update-apply.sh"], False),
    (["hooks/sandbox.py", "tests/test_migrate_layout.py"], False),
])
def test_the_slow_migration_test_is_left_out_unless_the_change_is_about_it(changed, out):
    test = "tests/test_migrate_layout.py"
    assert finder.left_out("hooks/sandbox.py", test, changed) is out
    assert finder.left_out("hooks/sandbox_rules.py", test, changed) is False
    assert finder.left_out("hooks/sandbox.py", "tests/test_guard_gaps.py", changed) is False


def test_every_left_out_entry_names_files_that_exist():
    root = Path(__file__).resolve().parents[1]
    for (changed, test), brought_back in finder.LEFT_OUT.items():
        for path in (changed, test, *brought_back):
            assert (root / path).exists(), f"LEFT_OUT names {path}, which is gone"
        assert test in finder.tests_for(root, changed), f"{test} no longer belongs to {changed}"


def test_a_package_file_has_no_tests_of_its_own(tmp_path):
    tree = _tree(tmp_path, {"tests/test_a.py": 'open("__init__.py")\n'})
    assert finder.tests_for(tree, "scripts/lib/__init__.py") == []
