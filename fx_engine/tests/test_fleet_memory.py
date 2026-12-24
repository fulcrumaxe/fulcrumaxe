"""The free-memory check before an agent is started (fx_engine/fleet/memory.py)."""

from __future__ import annotations

import pytest

from fx_engine.fleet import memory


def _meminfo(tmp_path, available_kb, free_kb=1):
    path = tmp_path / "meminfo"
    path.write_text(f"MemTotal: 16000000 kB\nMemFree: {free_kb} kB\nMemAvailable: {available_kb} kB\n")
    return path


def _config(tmp_path, text):
    path = tmp_path / "config.json"
    path.write_text(text)
    return path


def test_available_memory_counts_not_free_memory(tmp_path):
    ok, line = memory.check(_meminfo(tmp_path, 8 * 1024 * 1024, free_kb=1024), tmp_path / "none.json")
    assert (ok, line) == (True, "")


def test_below_the_default_limit_is_refused_with_both_figures(tmp_path):
    ok, line = memory.check(_meminfo(tmp_path, 1024 * 1024, free_kb=9999999), tmp_path / "none.json")
    assert not ok
    assert "blocked_reason=low_memory" in line and "1024 MB" in line and "2048 MB" in line
    assert "\n" not in line


@pytest.mark.parametrize("setting,allowed", [(512, True), (4096, False), (0, True)])
def test_the_project_sets_the_limit(tmp_path, setting, allowed):
    config = _config(tmp_path, f'{{"fleet_cap": 2, "min_free_memory_mb": {setting}}}')
    assert memory.check(_meminfo(tmp_path, 1024 * 1024), config)[0] is allowed


@pytest.mark.parametrize("text", ['{"min_free_memory_mb": "2GB"}', '{"min_free_memory_mb": -1}', "{"])
def test_a_setting_that_cannot_be_used_keeps_the_default_and_says_so(tmp_path, text):
    ok, line = memory.check(_meminfo(tmp_path, 1024 * 1024), _config(tmp_path, text))
    assert not ok
    assert line.startswith("NOTE: ") and "2048" in line


@pytest.mark.parametrize("content", [None, "", "MemFree: 5 kB\n", "MemAvailable: lots\n"])
def test_memory_that_cannot_be_read_lets_the_spawn_go_ahead(tmp_path, content):
    path = tmp_path / "meminfo"
    if content is not None:
        path.write_text(content)
    ok, line = memory.check(path, tmp_path / "none.json")
    assert ok
    assert "cannot be read" in line and "\n" not in line
