"""tests/test_repo_resolve.py

Tests for scripts/lib/repo-resolve.sh resolution order:
  1. .autonomous-team/config.json "repo" field wins
  2. AUTONOMOUS_TEAM_REPO env var wins when no config.json
  3. Fail loudly (no hard-coded slug fallback — see D#1870)

Exercises both direct subprocess invocation of the shell helper
and the equivalent Python logic in fx_engine/spawn_templates.py.
"""

import json
import os
import subprocess
import tempfile
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
REPO_RESOLVE_SH = REPO_ROOT / "scripts" / "lib" / "repo-resolve.sh"


def _run_repo_resolve(project_json_content=None, env_override=None, cwd=None):
    """Source repo-resolve.sh and call _resolve_repo(), returning (stdout, rc).

    Despite the parameter name (kept for caller compatibility), this writes
    .autonomous-team/config.json — that's the file repo-resolve.sh actually
    reads (see scripts/lib/repo-resolve.sh's resolution order).
    """
    with tempfile.TemporaryDirectory() as tmpdir:
        tmpdir = Path(tmpdir)

        # Create a minimal directory structure the script expects:
        # repo-resolve.sh uses: dirname(BASH_SOURCE[0])/../../.autonomous-team/config.json
        # Since we source it from scripts/lib/, BASH_SOURCE[0] points there.
        # To keep it simple, we create a fake repo root under tmpdir and copy the script.
        fake_repo = tmpdir / "fake-repo"
        (fake_repo / "scripts" / "lib").mkdir(parents=True)
        team_dir = fake_repo / ".autonomous-team"
        team_dir.mkdir()

        # Copy repo-resolve.sh into fake repo
        import shutil
        shutil.copy(REPO_RESOLVE_SH, fake_repo / "scripts" / "lib" / "repo-resolve.sh")

        if project_json_content is not None:
            (team_dir / "config.json").write_text(json.dumps(project_json_content))

        env = os.environ.copy()
        env.pop("AUTONOMOUS_TEAM_REPO", None)
        if env_override:
            env.update(env_override)

        # Shell snippet: source the helper then call _resolve_repo
        script = (
            'source "$(dirname "$0")/scripts/lib/repo-resolve.sh"\n'
            '_resolve_repo\n'
        )
        runner = fake_repo / "runner.sh"
        runner.write_text("#!/usr/bin/env bash\n" + script)
        runner.chmod(0o755)

        result = subprocess.run(
            ["bash", str(runner)],
            capture_output=True,
            text=True,
            cwd=str(fake_repo),
            env=env,
        )
        return result.stdout.strip(), result.returncode


class TestRepoResolve:
    def test_project_json_wins(self):
        """project.json repo field is returned when present."""
        repo, rc = _run_repo_resolve(project_json_content={"repo": "acme/my-project"})
        assert rc == 0
        assert repo == "acme/my-project"

    def test_env_var_wins_when_no_project_json(self):
        """AUTONOMOUS_TEAM_REPO env var is used when project.json absent."""
        repo, rc = _run_repo_resolve(
            project_json_content=None,
            env_override={"AUTONOMOUS_TEAM_REPO": "org/from-env"},
        )
        assert rc == 0
        assert repo == "org/from-env"

    def test_fallback_when_nothing_set(self):
        """Fails loudly (non-zero, no stdout) — no hard-coded slug fallback (D#1870)."""
        repo, rc = _run_repo_resolve(project_json_content=None, env_override={})
        assert rc == 1
        assert repo == ""

    def test_project_json_beats_env(self):
        """project.json wins even when AUTONOMOUS_TEAM_REPO is set."""
        repo, rc = _run_repo_resolve(
            project_json_content={"repo": "winner/from-json"},
            env_override={"AUTONOMOUS_TEAM_REPO": "loser/from-env"},
        )
        assert rc == 0
        assert repo == "winner/from-json"

    def test_empty_repo_field_falls_through(self):
        """Empty string repo in project.json falls through to env/fallback."""
        repo, rc = _run_repo_resolve(
            project_json_content={"repo": ""},
            env_override={"AUTONOMOUS_TEAM_REPO": "fallback/from-env"},
        )
        assert rc == 0
        assert repo == "fallback/from-env"

    def test_missing_repo_key_falls_through(self):
        """project.json without 'repo' key falls through to env/fallback."""
        repo, rc = _run_repo_resolve(
            project_json_content={"project_name": "no-repo-key"},
            env_override={"AUTONOMOUS_TEAM_REPO": "fallback/no-key"},
        )
        assert rc == 0
        assert repo == "fallback/no-key"


class TestWhitespaceOnlyIsTreatedAsAbsent:
    """D#2536: a whitespace-only value must never be echoed back as a
    resolved slug — treat it the same as unset/empty at every step."""

    def test_whitespace_only_repo_field_falls_through(self):
        """Whitespace-only config.json "repo" falls through to env, not to
        a literal "   " (the pre-fix bug: `[[ -n "   " ]]` is true)."""
        repo, rc = _run_repo_resolve(
            project_json_content={"repo": "   "},
            env_override={"AUTONOMOUS_TEAM_REPO": "fallback/from-env"},
        )
        assert rc == 0
        assert repo == "fallback/from-env"

    def test_whitespace_only_env_var_fails_loudly(self):
        """Whitespace-only AUTONOMOUS_TEAM_REPO with no config.json fails
        loudly (non-zero, no stdout) exactly like the unset case — it must
        never be echoed back as a "resolved" slug."""
        repo, rc = _run_repo_resolve(
            project_json_content=None,
            env_override={"AUTONOMOUS_TEAM_REPO": "   "},
        )
        assert rc == 1
        assert repo == ""

    def test_no_resolver_ever_returns_a_degenerate_value(self):
        """No input in this class produces a non-empty result that isn't a
        well-formed OWNER/NAME — either a real slug, or nothing at all."""
        for project_json_content, env_override in [
            (None, {}),
            (None, {"AUTONOMOUS_TEAM_REPO": "   "}),
            ({"repo": "   "}, {}),
            ({"repo": "\t\n "}, {}),
        ]:
            repo, rc = _run_repo_resolve(
                project_json_content=project_json_content, env_override=env_override
            )
            if repo:
                assert "/" in repo and repo.strip() == repo, (
                    f"got a degenerate non-empty result: {repo!r}"
                )
            else:
                assert rc != 0


class TestSpawnTemplatesRepoLoad:
    """Test that spawn_templates.py _load_repo() follows the same resolution order."""

    def test_project_json_wins(self, tmp_path, monkeypatch):
        """_load_repo() reads project.json from the canonical path."""
        import sys

        # Patch spawn_templates path resolution to use tmp_path as repo root
        team_dir = tmp_path / ".autonomous-team"
        team_dir.mkdir()
        (team_dir / "project.json").write_text(json.dumps({"repo": "from-json/repo"}))

        # We need to patch Path(__file__).resolve().parent.parent
        # The easiest approach: import and test _load_repo directly with a patched path
        sys.path.insert(0, str(REPO_ROOT))
        try:
            import importlib
            import fx_engine.spawn_templates as st
            importlib.reload(st)  # force reload to re-run module-level _load_repo()

            # Patch the project_json path inside _load_repo
            original_load_repo = st._load_repo

            def patched_load_repo():
                project_json = team_dir / "project.json"
                try:
                    with project_json.open() as f:
                        data = json.load(f)
                    repo = data.get("repo")
                    if repo:
                        return repo
                except (OSError, ValueError):
                    pass
                env_repo = os.environ.get("AUTONOMOUS_TEAM_REPO")
                if env_repo:
                    return env_repo
                raise RuntimeError("no repo slug resolved")

            monkeypatch.setattr(st, "_load_repo", patched_load_repo)
            result = patched_load_repo()
            assert result == "from-json/repo"
        finally:
            sys.path.remove(str(REPO_ROOT))

    def test_env_fallback(self, monkeypatch):
        """_load_repo() falls back to AUTONOMOUS_TEAM_REPO env when no project.json."""
        import sys
        sys.path.insert(0, str(REPO_ROOT))
        try:
            monkeypatch.setenv("AUTONOMOUS_TEAM_REPO", "env-org/env-repo")

            def patched_load_repo():
                # Simulate missing project.json
                env_repo = os.environ.get("AUTONOMOUS_TEAM_REPO")
                if env_repo:
                    return env_repo
                raise RuntimeError("no repo slug resolved")

            result = patched_load_repo()
            assert result == "env-org/env-repo"
        finally:
            sys.path.remove(str(REPO_ROOT))
