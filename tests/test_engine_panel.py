"""The engine panel's logic is JavaScript; run its tests with Node's own runner."""
import json
import re
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
PANEL = ROOT / "hooks" / "engine-panel"

# A declaration, not at the left margin, of a function whose first parameter is `$`.
NESTED_TAKES_DOLLAR = re.compile(
    r"^[ \t]+(?:export\s+)?(?:(?:async\s+)?function\b[^(\n]*\(\s*\$\s*[:,)]"
    r"|(?:const|let|var)\s+\w+[^=\n]*=\s*(?:async\s*)?(?:function\b[^(\n]*)?(?:\(\s*\$\s*[:,)]|\$\s*=>))",
    re.MULTILINE)


def test_hooks_json_names_a_module_that_exists():
    modules = json.loads((ROOT / "hooks" / "hooks.json").read_text())["modules"]
    assert [(ROOT / "hooks" / m).is_file() for m in modules] == [True]


def test_functions_given_dollar_are_declared_at_the_top():
    """Claude Code refuses a module that passes `$` to a function declared inside another."""
    assert not NESTED_TAKES_DOLLAR.findall((PANEL / "register.tsx").read_text())
    for refused in ("  async function a($: E) {}", "  function b<T>($) {}",
                    "  const c = async ($: E) => 1", "  let d = async $ => 1"):
        assert NESTED_TAKES_DOLLAR.search(refused), refused
    for fine in ("async function a($: E) {}", "  on('x', async ($, e) => 1)", "  const v = await f($)",
                 "  const w = ($.ui.x)"):
        assert not NESTED_TAKES_DOLLAR.search(fine), fine


def test_every_typed_name_is_exported_by_the_module():
    declared = re.findall(r"^export function (\w+)", (PANEL / "panel.d.mts").read_text(), re.MULTILINE)
    exported = re.findall(r"^export function (\w+)", (PANEL / "panel.mjs").read_text(), re.MULTILINE)
    assert declared and not set(declared) - set(exported)


def test_session_start_passes_the_event_on_before_anything_can_fail():
    source = (PANEL / "register.tsx").read_text()
    hook = source[source.index("on('session.start'"):source.index("on('command.run'")]
    assert 0 < hook.index("await next(e)") < hook.index("try {") < hook.index("$.command.register(") < hook.index("} catch")


@pytest.mark.skipif(shutil.which("node") is None, reason="node is not installed")
def test_panel_logic():
    done = subprocess.run(["node", "--test", str(ROOT / "tests" / "engine_panel.test.mjs")],
                          capture_output=True, text=True, timeout=120, cwd=ROOT)
    assert done.returncode == 0, done.stdout[-4000:] + done.stderr[-2000:]
