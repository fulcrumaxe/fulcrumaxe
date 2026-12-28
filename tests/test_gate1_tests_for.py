"""Which test files belong to a changed Python file (Gate 1's targeted run)."""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "lib"))

import gate1_tests_for as finder  # noqa: E402

FILE = "scripts/lib/thing.py"
P = 'P = ROOT / "scripts" / "lib" / "thing.py"\n'


def _tree(tmp_path: Path, files: dict[str, str]) -> Path:
    for name, text in {FILE: "", **files}.items():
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
    'mod = importlib.import_module("thing")\n',
])
def test_a_test_that_imports_the_module_belongs_to_it(tmp_path, text):
    tree = _tree(tmp_path, {"tests/test_a.py": text})
    assert finder.tests_for(tree, FILE) == ["tests/test_a.py"]


@pytest.mark.parametrize("text", [
    'SAMPLE = "run scripts/lib/thing.py push"\n',
    '"""scripts/lib/thing.py is not covered here."""\n',
    'EXCEPTIONS = ["scripts/lib/thing.py"]\n',
    P + 'subprocess.run(["git", "add", str(P)])\n',
    P + 'subprocess.run([sys.executable, "checker.py", str(P)])\n',
    P + 'assert "thing.py" in P.read_text()\n',
    P + 'subprocess.run([sys.executable, str(P)])\n',
    "from other.thing import x\n",
    "# import thing\n",
])
def test_a_mention_is_not_a_test(tmp_path, text):
    tree = _tree(tmp_path, {"tests/test_a.py": text})
    assert finder.tests_for(tree, FILE) == []


@pytest.mark.parametrize("script, runs", [
    ('python3 -I "$ROOT/scripts/lib/thing.py" go\n', True),
    ('T="$ROOT/scripts/lib/thing.py"\nOUT=$(timeout 8 python3 "$T" 2>&1)\n', True),
    ('# python3 scripts/lib/thing.py\n', False),
    ('grep -q "thing.py push" <<<"$OUT"\n', False),
    ("cat > s.json <<'EOF'\npython3 scripts/lib/thing.py\nEOF\n", False),
])
def test_a_shell_suite_belongs_when_it_runs_the_file(tmp_path, script, runs):
    tree = _tree(tmp_path, {"tests/test_a.sh": script})
    assert finder.tests_for(tree, FILE) == (["tests/test_a.sh"] if runs else [])


def test_the_name_of_the_test_file_is_enough_and_fixtures_do_not_count(tmp_path):
    tree = _tree(tmp_path, {
        "scripts/tests/test_two_words.py": "",
        "tests/test_near.py": "from two_words_more import x\nimport other_two_words\n",
        "tests/fixtures/test_sample.py": "import two_words\n",
    })
    assert finder.tests_for(tree, "scripts/ci/two-words.py") == ["scripts/tests/test_two_words.py"]


def test_with_two_files_of_one_name_the_bare_name_says_nothing(tmp_path):
    tree = _tree(tmp_path, {"other/thing.py": "", "tests/test_thing.py": "import thing\n",
                            "tests/test_b.py": "from scripts.lib import thing\n"})
    assert finder.tests_for(tree, FILE) == ["tests/test_b.py"]


def test_a_name_read_as_an_option_is_never_handed_on(tmp_path):
    tree = _tree(tmp_path, {"-kok or _test.py": "import thing\n", "!x_test.py": "import thing\n"})
    assert finder.tests_for(tree, FILE) == []


def test_a_package_file_has_no_tests_of_its_own(tmp_path):
    tree = _tree(tmp_path, {"tests/test_a.py": "import __init__\n"})
    assert finder.tests_for(tree, "scripts/lib/__init__.py") == []
