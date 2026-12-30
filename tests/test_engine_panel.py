"""The engine panel's logic is JavaScript; run its tests with Node's own runner."""
import json
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent


def test_hooks_json_names_a_module_that_exists():
    modules = json.loads((ROOT / "hooks" / "hooks.json").read_text())["modules"]
    assert [(ROOT / "hooks" / m).is_file() for m in modules] == [True]


@pytest.mark.skipif(shutil.which("node") is None, reason="node is not installed")
def test_panel_logic():
    done = subprocess.run(["node", "--test", str(ROOT / "tests" / "engine_panel.test.mjs")],
                          capture_output=True, text=True, timeout=120, cwd=ROOT)
    assert done.returncode == 0, done.stdout[-4000:] + done.stderr[-2000:]
