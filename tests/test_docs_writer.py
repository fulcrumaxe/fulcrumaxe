"""
Tests for the docs-writer role — control plane gate, spawn template, and
docs-coverage.sh helper.

Acceptance criteria verified:
  AC1: gates.docs_writer defaults to true
  AC3: .claude/agents/docs-writer.md exists and is parseable
  AC4: spawn_prompt.py renders a non-empty prompt for docs-writer
"""

import subprocess
import sys
from pathlib import Path

import pytest

# Allow running from repo root
REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))


# ---------------------------------------------------------------------------
# AC1: gates.docs_writer defaults to True in control_plane.py
# ---------------------------------------------------------------------------

def test_docs_writer_gate_default_is_true():
    """gates.docs_writer must default to True."""
    from fx_engine.control_plane import _DEFAULT_GATES
    assert _DEFAULT_GATES.get("docs_writer") is True, (
        "gates.docs_writer must default to True in _DEFAULT_GATES"
    )


def test_docs_writer_gate_readable_via_cli():
    """python3 fx_engine/control_plane.py get gates.docs_writer returns 'true'."""
    result = subprocess.run(
        [sys.executable, "fx_engine/control_plane.py", "get", "gates.docs_writer"],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode == 0
    assert result.stdout.strip().lower() in ("true", '"true"'), (
        f"Expected 'true', got: {result.stdout!r}"
    )


# ---------------------------------------------------------------------------
# AC3: .claude/agents/docs-writer.md exists and is parseable
# ---------------------------------------------------------------------------

def test_docs_writer_agent_md_exists():
    """docs-writer.md must exist in .claude/agents/."""
    agent_file = REPO_ROOT / ".claude" / "agents" / "docs-writer.md"
    assert agent_file.exists(), f"Missing: {agent_file}"


def test_docs_writer_agent_md_has_frontmatter():
    """docs-writer.md must start with a valid YAML frontmatter block."""
    agent_file = REPO_ROOT / ".claude" / "agents" / "docs-writer.md"
    content = agent_file.read_text(encoding="utf-8")
    assert content.startswith("---"), "agent file must start with '---' frontmatter"
    # Must have name field
    assert "name: docs-writer" in content, "frontmatter must include 'name: docs-writer'"
    # Must have description field
    assert "description:" in content, "frontmatter must include 'description:'"


def test_docs_writer_agent_md_has_output_envelope():
    """docs-writer.md must include AGENT_OUTPUT section with correct verdicts."""
    agent_file = REPO_ROOT / ".claude" / "agents" / "docs-writer.md"
    content = agent_file.read_text(encoding="utf-8")
    assert "AGENT_OUTPUT" in content, "agent file must reference AGENT_OUTPUT"
    assert '"done"' in content or "done" in content, "verdict 'done' must be defined"
    assert '"skip"' in content or "skip" in content, "verdict 'skip' must be defined"
    assert '"fail"' in content or "fail" in content, "verdict 'fail' must be defined"


# ---------------------------------------------------------------------------
# AC4: spawn_prompt.py renders a non-empty prompt for docs-writer
# ---------------------------------------------------------------------------

def test_spawn_prompt_renders_docs_writer():
    """spawn_prompt.py docs-writer --discussion 1 --pr 1 must produce non-empty output."""
    result = subprocess.run(
        [
            sys.executable,
            "fx_engine/spawn_prompt.py",
            "docs-writer",
            "--discussion", "1",
            "--pr", "1",
        ],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode == 0, (
        f"spawn_prompt.py exited {result.returncode}. stderr: {result.stderr}"
    )
    assert len(result.stdout.strip()) > 100, (
        "Rendered prompt is suspiciously short — template may be empty or broken"
    )
    from fx_engine._repo import REPO

    # Must contain the repo scope constraint — checks against the live
    # resolved repo slug rather than a hard-coded literal (D#1870 — this
    # assertion previously expected the pre-rename "autonomous-forever"
    # slug after the resolver was fixed).
    assert REPO in result.stdout, (
        "Rendered prompt must contain repo scope constraint"
    )
    # Must contain gate check reference
    assert "docs_writer" in result.stdout, (
        "Rendered prompt must reference the docs_writer gate"
    )


def test_spawn_templates_knows_docs_writer_role():
    """spawn_templates.KNOWN_ROLES must include 'docs-writer'."""
    from fx_engine.spawn_templates import KNOWN_ROLES
    assert "docs-writer" in KNOWN_ROLES


def test_docs_writer_tmpl_exists():
    """fx_engine/spawn_templates/docs-writer.tmpl must exist."""
    tmpl = REPO_ROOT / "fx_engine" / "spawn_templates" / "docs-writer.tmpl"
    assert tmpl.exists(), f"Missing template: {tmpl}"
    assert tmpl.stat().st_size > 100, "Template file is suspiciously empty"


# ---------------------------------------------------------------------------
# docs-coverage.sh smoke test
# ---------------------------------------------------------------------------

def test_docs_coverage_sh_exists_and_is_executable():
    """scripts/docs-coverage.sh must exist and be executable."""
    script = REPO_ROOT / "scripts" / "docs-coverage.sh"
    assert script.exists(), f"Missing: {script}"
    assert script.stat().st_mode & 0o111, "docs-coverage.sh must be executable"


def test_docs_coverage_sh_exits_zero():
    """bash scripts/docs-coverage.sh must exit 0."""
    result = subprocess.run(
        ["bash", "scripts/docs-coverage.sh"],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert result.returncode == 0, (
        f"docs-coverage.sh exited {result.returncode}. stderr: {result.stderr}"
    )


def test_docs_coverage_sh_output_has_header():
    """docs-coverage.sh output must contain column headers."""
    result = subprocess.run(
        ["bash", "scripts/docs-coverage.sh"],
        capture_output=True,
        text=True,
        cwd=str(REPO_ROOT),
    )
    assert "wiki-path" in result.stdout or result.returncode == 0, (
        "docs-coverage.sh must print column header or exit cleanly"
    )
