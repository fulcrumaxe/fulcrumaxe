"""
Tests for fx_engine/state_paths.py

D#1810: STATE_DIR / STATS_DB / STATE_DB / AUDIT_LOG / CIRCUIT_BREAKER_HISTORY
/ BLACKBOARD_DIR / EXTERNAL_INTAKE_BASELINES / PARITY_HISTORY used to be
module-level constants frozen at import time, which defeated a later
AUTONOMOUS_TEAM_STATE_DIR override (the whole test suite was silently
writing into the production runtime-state dir). They are now resolved via a
PEP 562 module __getattr__ on every access, so import order no longer
matters, plus a PYTEST_CURRENT_TEST fail-closed guard that converts a
missed module-level import elsewhere in the tree into a loud failure
instead of a silent write to production.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

import fx_engine.state_paths as sp

_REPO_ROOT = Path(__file__).resolve().parent.parent

_STATE_DIR_DERIVED_NAMES = (
    "STATE_DIR",
    "STATS_DB",
    "STATE_DB",
    "AUDIT_LOG",
    "CIRCUIT_BREAKER_HISTORY",
    "BLACKBOARD_DIR",
    "EXTERNAL_INTAKE_BASELINES",
)
_ALL_EXPORTED_NAMES = _STATE_DIR_DERIVED_NAMES + ("PARITY_HISTORY",)


# ---------------------------------------------------------------------------
# Module shape — the PEP 562 mechanism itself
# ---------------------------------------------------------------------------


class TestModuleShape:
    def test_has_module_getattr(self):
        # Spec item 1: `hasattr(s, '__getattr__')` -> True
        assert hasattr(sp, "__getattr__")

    def test_constants_absent_from_module_globals(self):
        # Spec item 2: `'STATS_DB' in vars(s)` -> False. This is what makes
        # __getattr__ fire for these names at all — a name present in
        # module globals never reaches __getattr__.
        for name in _ALL_EXPORTED_NAMES:
            assert name not in vars(sp), f"{name} must not be a module global"


# ---------------------------------------------------------------------------
# AC-1 / AC-2 — pytest guard
# ---------------------------------------------------------------------------


class TestPytestGuard:
    @pytest.mark.parametrize("name", _STATE_DIR_DERIVED_NAMES)
    def test_ac1_guard_raises_without_state_dir_under_pytest(self, monkeypatch, name):
        """AC-1: PYTEST_CURRENT_TEST set, AUTONOMOUS_TEAM_STATE_DIR unset ->
        raise instead of resolving under ~/.autonomous-forever-state/."""
        monkeypatch.setenv("PYTEST_CURRENT_TEST", "fake::test (call)")
        monkeypatch.delenv("AUTONOMOUS_TEAM_STATE_DIR", raising=False)
        monkeypatch.delenv("STATS_DB_PATH", raising=False)

        with pytest.raises(sp.UnsandboxedStatePathError) as excinfo:
            getattr(sp, name)
        # The message must name the offending variable — that's what makes
        # AC-1 actionable for a human, not just AC-5's grep.
        assert name in str(excinfo.value)

    def test_ac2_guard_does_not_misfire_with_state_dir_set(self, monkeypatch, tmp_path):
        """AC-2: PYTEST_CURRENT_TEST set AND AUTONOMOUS_TEAM_STATE_DIR set ->
        every path resolves under the temp dir and nothing raises."""
        monkeypatch.setenv("PYTEST_CURRENT_TEST", "fake::test (call)")
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
        monkeypatch.delenv("STATS_DB_PATH", raising=False)

        assert sp.STATE_DIR == tmp_path
        assert sp.STATS_DB == tmp_path / "stats.duckdb"
        assert sp.STATE_DB == tmp_path / "state.db"
        assert sp.AUDIT_LOG == tmp_path / "audit.jsonl"
        assert sp.CIRCUIT_BREAKER_HISTORY == tmp_path / "circuit-breaker-history.jsonl"
        assert sp.BLACKBOARD_DIR == tmp_path / "blackboard"
        assert sp.EXTERNAL_INTAKE_BASELINES == tmp_path / "external-intake-baselines.json"

    def test_stats_db_path_override_bypasses_guard(self, monkeypatch, tmp_path):
        """STATS_DB_PATH is an explicit override and wins outright, even
        under pytest with AUTONOMOUS_TEAM_STATE_DIR unset — matches existing
        precedent in agent_run_tracker._db_path(), which checks
        STATS_DB_PATH before anything state-dir-derived."""
        monkeypatch.setenv("PYTEST_CURRENT_TEST", "fake::test (call)")
        monkeypatch.delenv("AUTONOMOUS_TEAM_STATE_DIR", raising=False)
        override = tmp_path / "custom-stats.duckdb"
        monkeypatch.setenv("STATS_DB_PATH", str(override))

        assert sp.STATS_DB == override

    def test_parity_history_not_covered_by_guard(self, monkeypatch, tmp_path):
        """PARITY_HISTORY is repo-relative, not STATE_DIR-derived, and never
        resolves under ~/.autonomous-forever-state/ — the guard's own
        condition (AC-1's wording) doesn't apply to it."""
        monkeypatch.setenv("PYTEST_CURRENT_TEST", "fake::test (call)")
        monkeypatch.delenv("AUTONOMOUS_TEAM_STATE_DIR", raising=False)
        monkeypatch.delenv("PARITY_HISTORY_PATH", raising=False)

        # Must not raise.
        assert sp.PARITY_HISTORY == _REPO_ROOT / ".autonomous-team" / "parity-history.jsonl"

    def test_real_world_verification_probe(self):
        """Mirrors the Discussion's own regression-gate command:
        `PYTEST_CURRENT_TEST=x python3 -c "import fx_engine.state_paths as s; s.STATS_DB"`
        must exit non-zero — this was verified to print the production path
        and exit 0 on main before this Spec."""
        env = dict(os.environ)
        env.pop("AUTONOMOUS_TEAM_STATE_DIR", None)
        env.pop("STATS_DB_PATH", None)
        env["PYTEST_CURRENT_TEST"] = "x"
        result = subprocess.run(
            [sys.executable, "-c", "import fx_engine.state_paths as s; s.STATS_DB"],
            cwd=str(_REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
        )
        assert result.returncode != 0, (
            f"expected non-zero exit; stdout={result.stdout!r} stderr={result.stderr!r}"
        )
        assert ".autonomous-forever-state" not in result.stdout
        assert "NOT ISOLATED" not in result.stdout


# ---------------------------------------------------------------------------
# AC-3 — the actual bug: import-order independence
# ---------------------------------------------------------------------------


class TestCallTimeResolution:
    def test_ac3_agent_run_tracker_db_path_follows_late_env_set(self, monkeypatch, tmp_path):
        """AC-3: fx_engine.state_paths (and, transitively, agent_run_tracker)
        is already imported at collection time in this process — in the
        buggy version that alone was enough to freeze STATS_DB. Set
        AUTONOMOUS_TEAM_STATE_DIR *after* that import and confirm
        agent_run_tracker._db_path() still follows it. This is the exact
        scenario that was broken on main."""
        import fx_engine.agent_run_tracker as art  # already-imported module, on purpose

        monkeypatch.delenv("STATS_DB_PATH", raising=False)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))

        result = art._db_path()
        assert str(result).startswith(str(tmp_path)), (
            f"NOT ISOLATED — resolved to {result}, expected under {tmp_path}"
        )


# ---------------------------------------------------------------------------
# AC-4 / AC-5 — no module-level freeze survives, no PR-3 file touched
# ---------------------------------------------------------------------------

# Files that used to carry D#1908 PR 3 work — the legacy `legacy.exists() and
# not legacy.is_symlink()` branch that points a resolver at an in-repo copy.
#
# This set used to hold eleven names. Nine of them came off it in D#1967, which
# had to delete those files' duplicate stats.duckdb / audit.jsonl resolvers
# outright to get to one resolver per path; removing the resolver removed the
# legacy branch with it, so there is no PR 3 work left in them to reserve:
#   agent_run_reader, agent_run_tracker, migrations/001_drop_dead_metrics,
#   stats/anomaly_detector, stats/scheduled_jobs, stats/sdk_vs_cc,
#   stats_freshness_watchdog, stats_reader, stats_writer.
# The last two — fx_engine/blackboard.py and fx_engine/migrate_to_sqlite.py (the
# latter reserved by name only; it is an unrelated flat-file migration, not
# touched by this work) — came off in D#1908 PR 3 itself, which deleted the
# is_symlink() branch from fx_engine/blackboard.py and fx_engine/db.py (the only
# two `grep -rn "is_symlink()" --include=*.py fx_engine/` matches at spec time)
# and collapsed both onto state_paths.resolve(). The reservation is
# discharged; the set stays empty rather than being deleted so a future PR
# that reintroduces this pattern somewhere has an obvious place to add itself
# back.
_PR3_FORBIDDEN_FILES: set[str] = set()

# The patterns, the scan set and the enumeration all live in
# scripts/ci/state-paths-freeze-guard.py, which is the copy CI actually runs
# (via scripts/ci/run-guards.sh, inside `backend (import-smoke)`). Nothing
# below restates any of them as a literal: a test that re-writes another
# module's rules in its own words keeps passing while the two drift apart, and
# the drift is invisible because both sides are green. The hyphenated filename
# is not importable by name, so it is loaded by path — the same shape
# tests/test_audit_repo_plane.py and tests/test_cross_file_detector.py use for
# their scripts.
_GUARD_PATH = _REPO_ROOT / "scripts" / "ci" / "state-paths-freeze-guard.py"


def _load_guard():
    spec = importlib.util.spec_from_file_location("state_paths_freeze_guard", _GUARD_PATH)
    assert spec and spec.loader, f"cannot load {_GUARD_PATH}"
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = _load_guard()


def _init_repo(root: Path) -> None:
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)


def _stage(root: Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    subprocess.run(["git", "-C", str(root), "add", "--", rel], check=True)


class TestNoModuleLevelFreeze:
    def test_ac5_no_module_level_state_paths_constant_import(self):
        """AC-5 (import half): no tracked, in-scope source file imports a
        state_paths constant by value at module level."""
        result = guard.scan(_REPO_ROOT)
        assert result.import_offenders == [], (
            "module-level state_paths constant import(s):\n"
            + "\n".join(result.import_offenders)
        )

    def test_ac5_no_module_level_freeze_in_db_py(self):
        """AC-5 (db.py half): no `_?[A-Z_]+ *= *_?[a-z_]+\\(\\)` pattern
        survives in fx_engine/db.py. This is the one sanctioned D#1810
        crossing into db.py (`_DB_PATH = _resolve_db_path()`) and it must
        not come back."""
        result = guard.scan(_REPO_ROOT)
        assert result.freeze_offenders == [], result.freeze_offenders

    def test_every_enumerated_file_was_actually_read(self):
        """Enumerating a file is not reading it. The guard shipped a review
        round reporting the enumerated total as the scanned total, so a
        tracked file missing from the working tree left the number unmoved
        and the verdict green. A pass now means every file was opened."""
        result = guard.scan(_REPO_ROOT)
        assert result.read == result.files

    def test_scan_reads_the_index_not_the_working_tree(self, tmp_path):
        """The defect this replaced: an untracked file on the checkout was
        read as repo content, so local debris failed the check on a repo that
        was clean. Staged offender reported, untracked offender not — the
        pair is what separates enumerating from git from an exclusion list
        for whichever directory happened to hold the debris."""
        _init_repo(tmp_path)
        _stage(tmp_path, "fx_engine/db.py", "def _resolve_db_path():\n    return None\n")
        _stage(tmp_path, "fx_engine/staged.py", "from fx_engine.state_paths import STATS_DB\n")
        (tmp_path / "fx_engine" / "untracked.py").write_text(
            "from fx_engine.state_paths import STATS_DB\n", encoding="utf-8"
        )

        result = guard.scan(tmp_path)

        assert result.import_offenders == [
            "fx_engine/staged.py:1: from fx_engine.state_paths import STATS_DB"
        ]

    def test_scan_of_an_empty_index_raises(self, tmp_path):
        """Zero files scanned must never report zero offenders — a guard that
        can enumerate nothing has to stop, not pass. `match=` is load-bearing:
        scan() has five separate refusals and a bare `raises` here passed
        against a build with this one deleted, because a later refusal fired
        instead and the test could not tell the difference."""
        _init_repo(tmp_path)
        with pytest.raises(guard.ScanRefusal, match="empty index"):
            guard.scan_files(tmp_path)

    def test_scan_of_an_index_with_no_source_files_raises(self, tmp_path):
        """A non-empty index that contains nothing this guard reads is the
        same failure wearing a disguise — still zero files scanned."""
        _init_repo(tmp_path)
        _stage(tmp_path, "README.md", "# fixture\n")
        with pytest.raises(guard.ScanRefusal, match="in-scope"):
            guard.scan_files(tmp_path)

    def test_scan_without_a_tracked_db_py_raises(self, tmp_path):
        """The db.py half has its own way of scanning nothing: the file it
        reads is named by a constant, so a rename would leave that half
        silently checking a path that no longer exists."""
        _init_repo(tmp_path)
        _stage(tmp_path, "fx_engine/other.py", "x = 1\n")
        with pytest.raises(guard.ScanRefusal, match="db.py"):
            guard.scan(tmp_path)

    def test_scan_refuses_a_tracked_file_it_could_not_read(self, tmp_path):
        """Staged offender, then removed from the working tree. The blob is
        still in the index and is what a commit would write, so a guard that
        skips the unreadable file reports the offender as clean — measured
        on the real tree before this was fixed: identical index, `FAIL` with
        the file present and `PASS` with it deleted."""
        _init_repo(tmp_path)
        _stage(tmp_path, "fx_engine/db.py", "def _resolve_db_path():\n    return None\n")
        _stage(tmp_path, "fx_engine/vanished.py", "from fx_engine.state_paths import STATS_DB\n")
        (tmp_path / "fx_engine" / "vanished.py").unlink()

        with pytest.raises(guard.ScanRefusal, match="could not be read"):
            guard.scan(tmp_path)

    def test_scan_refuses_when_it_read_nothing_at_all(self, tmp_path):
        """The same degradation taken to the end: every working-tree copy
        gone, the index intact. The old code printed the full enumerated
        total and passed, having opened no file at all."""
        _init_repo(tmp_path)
        _stage(tmp_path, "fx_engine/db.py", "def _resolve_db_path():\n    return None\n")
        _stage(tmp_path, "fx_engine/vanished.py", "from fx_engine.state_paths import STATS_DB\n")
        (tmp_path / "fx_engine" / "db.py").unlink()
        (tmp_path / "fx_engine" / "vanished.py").unlink()

        with pytest.raises(guard.ScanRefusal, match="read 0 of 2"):
            guard.scan(tmp_path)

    def test_scan_names_a_tracked_path_that_escapes_the_checkout(self, tmp_path):
        """git_tracked_files resolves symlinks, so a tracked symlink pointing
        outside the checkout used to raise an uncaught ValueError out of
        relative_to — a traceback where every other stop is a named FAIL."""
        outside = tmp_path / "outside"
        outside.mkdir()
        (outside / "elsewhere.py").write_text("x = 1\n", encoding="utf-8")
        repo = tmp_path / "repo"
        repo.mkdir()
        _init_repo(repo)
        _stage(repo, "fx_engine/db.py", "def _resolve_db_path():\n    return None\n")
        (repo / "link.py").symlink_to(outside / "elsewhere.py")
        subprocess.run(["git", "-C", str(repo), "add", "--", "link.py"], check=True)

        with pytest.raises(guard.ScanRefusal, match="resolve outside"):
            guard.scan(repo)

    def test_db_py_freeze_pattern_still_matches_the_shape_it_bans(self):
        """The regex is the guard's, not a copy — this pins what it matches,
        so a change that silently narrows it fails here."""
        assert guard.DB_PY_FREEZE_RE.match("_DB_PATH = _resolve_db_path()")
        assert guard.BANNED_IMPORT_RE.match("from fx_engine.state_paths import STATS_DB")

    def test_ac4_no_pr3_forbidden_file_in_diff(self):
        """AC-4: git diff --name-only origin/main...HEAD must not contain a
        file that still has D#1908 PR 3 work in it. Skips gracefully if
        origin/main isn't available (e.g. a shallow or offline checkout).

        _PR3_FORBIDDEN_FILES is empty as of D#1908 PR 3 — see the comment on
        it for the history. This assertion is a no-op set intersection now,
        kept so a future PR that reintroduces the legacy-branch pattern has
        an existing hook to reserve a file against. The db.py lines-38-41
        range guard that used to live here was removed in the same PR: PR 3
        deleted those exact lines (the legacy is_symlink() branch) on
        purpose, so a guard forbidding that edit would fail PR 3's own
        branch."""
        result = subprocess.run(
            ["git", "diff", "--name-only", "origin/main...HEAD"],
            cwd=str(_REPO_ROOT),
            capture_output=True,
            text=True,
        )
        if result.returncode != 0:
            pytest.skip(f"origin/main not available for diff: {result.stderr.strip()}")
        changed = set(result.stdout.splitlines())
        touched_pr3 = changed & _PR3_FORBIDDEN_FILES
        assert not touched_pr3, f"touched D#1908 PR 3 files: {touched_pr3}"


# ---------------------------------------------------------------------------
# AC-7 — resolved values unchanged (behaviour-preserving)
# ---------------------------------------------------------------------------


class TestBehaviorPreserving:
    @pytest.mark.parametrize(
        "name,suffix",
        [
            ("STATS_DB", "stats.duckdb"),
            ("STATE_DB", "state.db"),
            ("AUDIT_LOG", "audit.jsonl"),
            ("CIRCUIT_BREAKER_HISTORY", "circuit-breaker-history.jsonl"),
            ("BLACKBOARD_DIR", "blackboard"),
            ("EXTERNAL_INTAKE_BASELINES", "external-intake-baselines.json"),
        ],
    )
    def test_ac7_state_dir_derived_paths_unchanged(self, monkeypatch, tmp_path, name, suffix):
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
        monkeypatch.delenv("STATS_DB_PATH", raising=False)
        assert getattr(sp, name) == tmp_path / suffix

    def test_ac7_state_dir_itself_unchanged(self, monkeypatch, tmp_path):
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
        assert sp.STATE_DIR == tmp_path

    def test_ac7_default_state_dir_unchanged(self, monkeypatch):
        """No override, and not under pytest (guard cleared) — matches the
        pre-D#1810 default exactly: ~/.autonomous-forever-state/."""
        monkeypatch.delenv("AUTONOMOUS_TEAM_STATE_DIR", raising=False)
        monkeypatch.delenv("STATS_DB_PATH", raising=False)
        monkeypatch.delenv("PYTEST_CURRENT_TEST", raising=False)
        assert sp.STATE_DIR == Path.home() / ".autonomous-forever-state"
        assert sp.STATS_DB == Path.home() / ".autonomous-forever-state" / "stats.duckdb"

    def test_ac7_parity_history_unchanged(self, monkeypatch):
        monkeypatch.delenv("PARITY_HISTORY_PATH", raising=False)
        assert sp.PARITY_HISTORY == _REPO_ROOT / ".autonomous-team" / "parity-history.jsonl"

    def test_ac7_parity_history_path_override_unchanged(self, monkeypatch, tmp_path):
        override = tmp_path / "custom-parity-history.jsonl"
        monkeypatch.setenv("PARITY_HISTORY_PATH", str(override))
        assert sp.PARITY_HISTORY == override


# ---------------------------------------------------------------------------
# AC-8 — STATS_DB_PATH folded into the single resolver
# ---------------------------------------------------------------------------


class TestStatsDbPathFolded:
    def test_ac8_documented_in_module_docstring(self):
        assert "STATS_DB_PATH" in (sp.__doc__ or "")

    def test_ac8_stats_db_path_takes_precedence_over_state_dir(self, monkeypatch, tmp_path):
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path / "state"))
        override = tmp_path / "override.duckdb"
        monkeypatch.setenv("STATS_DB_PATH", str(override))
        assert sp.STATS_DB == override

    def test_ac8_falls_back_to_state_dir_when_unset(self, monkeypatch, tmp_path):
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(tmp_path))
        monkeypatch.delenv("STATS_DB_PATH", raising=False)
        assert sp.STATS_DB == tmp_path / "stats.duckdb"


# ---------------------------------------------------------------------------
# AC-9 — for_project() and ensure_state_dir() untouched in behaviour
# ---------------------------------------------------------------------------


class TestEnsureStateDir:
    def test_creates_missing_dir(self, monkeypatch, tmp_path):
        target = tmp_path / "brand-new-state"
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(target))
        assert not target.exists()

        sp.ensure_state_dir()

        assert target.is_dir()

    def test_creates_blackboard_subdir(self, monkeypatch, tmp_path):
        target = tmp_path / "state-with-bb"
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(target))

        sp.ensure_state_dir()

        assert (target / "blackboard").is_dir()

    def test_idempotent_when_dir_exists(self, monkeypatch, tmp_path):
        target = tmp_path / "existing-state"
        target.mkdir()
        (target / "blackboard").mkdir()
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(target))

        # Should not raise
        sp.ensure_state_dir()
        sp.ensure_state_dir()

        assert target.is_dir()

    def test_returns_state_dir(self, monkeypatch, tmp_path):
        target = tmp_path / "ret-test"
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(target))
        result = sp.ensure_state_dir()
        assert result == target


class TestForProject:
    def test_for_project_fallback_state_dir(self, monkeypatch, tmp_path):
        monkeypatch.setattr(Path, "home", lambda: tmp_path)
        paths = sp.for_project("nonexistent-project")
        assert paths.state_dir == tmp_path / ".nonexistent-project-state"
        assert paths.repo is None


class TestForProjectServedStateDir:
    """for_project() consults this process's own STATE_DIR (D#2259) before
    falling back to the home-anchored conventions, so an adopter whose state
    dir sits outside $HOME can resolve without a marker file under $HOME."""

    def test_served_dir_match_by_project_name(self, monkeypatch, tmp_path):
        empty_home = tmp_path / "empty-home"
        empty_home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".gatekeep-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps(
                {
                    "project_name": "gatekeep",
                    "project_repo": "autonomous-agent-7/fulcrumaxe",
                    "state_dir": str(served_dir),
                }
            )
        )
        monkeypatch.setattr(Path, "home", lambda: empty_home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("gatekeep")

        assert paths.state_dir == served_dir
        assert paths.stats_db == served_dir / "stats.duckdb"
        assert paths.repo == "autonomous-agent-7/fulcrumaxe"

    def test_served_dir_name_mismatch_declines(self, monkeypatch, tmp_path):
        """A served dir belonging to a different project must decline, not
        hijack — the request falls through to the home-anchored convention."""
        home = tmp_path / "home"
        home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".gatekeep-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps({"project_name": "gatekeep", "state_dir": str(served_dir)})
        )
        monkeypatch.setattr(Path, "home", lambda: home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("autonomous-forever")

        assert paths.state_dir == home / ".autonomous-forever-state"

    def test_served_dir_unresolvable_under_pytest_falls_back(self, monkeypatch, tmp_path):
        """AUTONOMOUS_TEAM_STATE_DIR unset under pytest -> _state_dir() raises
        UnsandboxedStatePathError; _served_state_dir() must swallow it and
        for_project() must still return the home-anchored fallback."""
        monkeypatch.setattr(Path, "home", lambda: tmp_path)
        monkeypatch.delenv("AUTONOMOUS_TEAM_STATE_DIR", raising=False)

        paths = sp.for_project("nonexistent-project")

        assert paths.state_dir == tmp_path / ".nonexistent-project-state"
        assert paths.repo is None

    def test_served_dir_relative_falls_back(self, monkeypatch, tmp_path):
        """A relative AUTONOMOUS_TEAM_STATE_DIR raises RelativeStateDirError
        from _state_dir() — that must be swallowed too."""
        monkeypatch.setattr(Path, "home", lambda: tmp_path)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", "relative-junk")

        paths = sp.for_project("anything")

        assert paths.state_dir == tmp_path / ".anything-state"

    def test_served_dir_malformed_json_falls_back(self, monkeypatch, tmp_path):
        home = tmp_path / "home"
        home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".gatekeep-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text("not json{")
        monkeypatch.setattr(Path, "home", lambda: home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("gatekeep")

        assert paths.state_dir == home / ".gatekeep-state"

    def test_served_dir_missing_runtime_file_falls_back(self, monkeypatch, tmp_path):
        home = tmp_path / "home"
        home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".gatekeep-state"
        served_dir.mkdir(parents=True)
        monkeypatch.setattr(Path, "home", lambda: home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("gatekeep")

        assert paths.state_dir == home / ".gatekeep-state"

    def test_served_dir_legacy_file_matches_by_directory_basename(self, monkeypatch, tmp_path):
        """A runtime file predating the project_name field is still matched,
        via the directory basename convention."""
        empty_home = tmp_path / "empty-home"
        empty_home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".gatekeep-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(json.dumps({"ports": {"vite": 5188}}))
        monkeypatch.setattr(Path, "home", lambda: empty_home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("gatekeep")

        assert paths.state_dir == served_dir


class TestForProjectServedStateDirRepoNameMatch:
    """D#2435: a served dir also belongs to *name* when its declared repo's
    name half matches, even under a different project_name — this is how a
    project with two identities (here: "autonomous-forever" vs "fulcrumaxe")
    gets served from the one directory that actually holds its data, without
    migrating anything."""

    def test_served_dir_matches_by_project_repo_name_half(self, monkeypatch, tmp_path):
        """The exact live shape: project_name is the old identity, but
        project_repo's name half is the new one the dashboard now asks for."""
        empty_home = tmp_path / "empty-home"
        empty_home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".autonomous-forever-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps(
                {
                    "project_name": "autonomous-forever",
                    "project_repo": "autonomous-agent-7/fulcrumaxe",
                    "state_dir": str(served_dir),
                }
            )
        )
        monkeypatch.setattr(Path, "home", lambda: empty_home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("fulcrumaxe")

        assert paths.state_dir == served_dir
        assert paths.stats_db == served_dir / "stats.duckdb"
        assert paths.repo == "autonomous-agent-7/fulcrumaxe"

        # And the incumbent name must still resolve to the same directory.
        paths_incumbent = sp.for_project("autonomous-forever")
        assert paths_incumbent.state_dir == served_dir

    def test_served_dir_matches_by_repo_field_name_half(self, monkeypatch, tmp_path):
        """Same rule, via the plain `repo` key instead of `project_repo`."""
        empty_home = tmp_path / "empty-home"
        empty_home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".other-name-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps(
                {
                    "project_name": "other-name",
                    "repo": "someowner/target-project",
                    "state_dir": str(served_dir),
                }
            )
        )
        monkeypatch.setattr(Path, "home", lambda: empty_home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("target-project")

        assert paths.state_dir == served_dir

    def test_unrelated_project_still_declines(self, monkeypatch, tmp_path):
        """A name that matches neither project_name, basename, nor the repo's
        name half must still fall through to the home-anchored convention —
        the new rule must not turn the resolver into a catch-all."""
        home = tmp_path / "home"
        home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".autonomous-forever-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps(
                {
                    "project_name": "autonomous-forever",
                    "project_repo": "autonomous-agent-7/fulcrumaxe",
                    "state_dir": str(served_dir),
                }
            )
        )
        monkeypatch.setattr(Path, "home", lambda: home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("some-other-project")

        assert paths.state_dir == home / ".some-other-project-state"

    def test_empty_repo_field_does_not_match_empty_name_segment(self, monkeypatch, tmp_path):
        """A malformed slug (empty, or ending in "/") must not match through
        an empty name-half comparison — the guard has to be total, not rely
        on for_project()'s own name validation."""
        home = tmp_path / "home"
        home.mkdir()
        served_dir = tmp_path / "elsewhere" / ".weird-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps(
                {
                    "project_name": "weird",
                    "project_repo": "someowner/",
                    "state_dir": str(served_dir),
                }
            )
        )
        monkeypatch.setattr(Path, "home", lambda: home)
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        paths = sp.for_project("anything-else")

        assert paths.state_dir == home / ".anything-else-state"

    def test_served_dir_empty_repo_field_never_matches_empty_name(self, monkeypatch, tmp_path):
        """The guard must be total on its own terms: an empty repo-derived
        name-half must not match an empty *name*, even though for_project()
        already rejects an empty name via _PROJECT_NAME_RE before this
        function ever runs. Calls the private resolver directly so the guard
        is exercised without relying on that caller-side validation."""
        served_dir = tmp_path / ".blank-state"
        served_dir.mkdir(parents=True)
        (served_dir / "dashboard-runtime.json").write_text(
            json.dumps({"project_name": "blank", "project_repo": "", "state_dir": str(served_dir)})
        )
        monkeypatch.setenv("AUTONOMOUS_TEAM_STATE_DIR", str(served_dir))

        assert sp._served_state_dir("") is None
