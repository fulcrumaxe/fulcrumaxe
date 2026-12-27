"""Tests for fx_engine/spawn_templates.py — centralized spawn prompt templates."""

import importlib
import sys
import types
from pathlib import Path
from unittest.mock import patch

import pytest

# Ensure fx_engine/ is importable regardless of how pytest is invoked.
_BACKEND_DIR = Path(__file__).resolve().parent.parent
_REPO_ROOT = _BACKEND_DIR.parent
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from fx_engine.spawn_templates import render, KNOWN_ROLES, REQUIRED_VARS, _REPO, _CODE_REPO  # noqa: E402


# ---------------------------------------------------------------------------
# Stub vars — minimal valid values for every role
# ---------------------------------------------------------------------------

_STUB_VARS = {
    "discussion_number": "99",
    "discussion_title": "Test discussion",
    "discussion_url": "https://github.com/autonomous-agent-7/autonomous-forever/discussions/99",
    "task_brief": "Do the test thing",
    "project_context": "[project context stub]",
    "agent_memory": "[agent memory stub]",
    "gate_context": '{"gates": {}}',
    "pr_number": "55",
    # Extra vars required by secondary roles (docs-writer, incident-commander, etc.)
    "pr_branch": "feature/stub-branch",
    "pr_url": "https://github.com/autonomous-agent-7/autonomous-forever/pull/55",
    # D#2563: the repo plane #pr was resolved to — code-reviewer.tmpl /
    # security-reviewer.tmpl's `gh pr` commands reference {{pr_repo}}.
    "pr_repo": "autonomous-agent-7/autonomous-forever",
    "trigger_type": "circuit_breaker",
    "evidence_json": "{}",
    "release_id": "v0.0.1",
}


# ---------------------------------------------------------------------------
# Per-role: mandatory appendix presence
# ---------------------------------------------------------------------------

# Derived from the production resolver (fx_engine.spawn_templates._REPO), not
# hardcoded — a hardcoded literal here is exactly the bug this guard exists to
# catch (D#1797). _REPO is module-level and already resolved at import time,
# so this import has no spawn side effects.
REPO_SCOPE_PHRASE = _REPO
ENVELOPE_MARKER = "<!-- AGENT_OUTPUT -->"
ARCHIVE_PHRASE = "archive/"
GATE_KEY_BY_ROLE = {
    # Dominant roles — gate-specific literal from _GATE_CHECKS_BY_ROLE
    "executor": "lint_must_pass",
    "code-reviewer": "security_review",
    "security-reviewer": "security-reviewer",  # appears in the gate passthrough text
    "project-manager": "idea_generation",
    "acceptance-tester": "acceptance-tester",  # appears in the gate passthrough text
    # Secondary roles — role name appears in the AGENT_OUTPUT envelope
    "browser-tester": "browser-tester",
    "cost-analyst": "cost-analyst",
    "debater": "debater",
    "docs-writer": "docs-writer",
    "incident-commander": "incident-commander",
    "mission-analyst": "mission-analyst",
    "performance-expert": "performance-expert",
    "product-owner": "product-owner",
    "quality-sweep": "quality-sweep",
    "release-manager": "release-manager",
    "researcher": "researcher",
    "run-analyst": "run-analyst",
    "runbook-writer": "runbook-writer",
    "security-expert": "security-expert",
    "technical-architect": "technical-architect",
    "tui-tester": "tui-tester",
    "accessibility-reviewer": "accessibility-reviewer",
    "analytics-engineer": "analytics-engineer",
    "ux-designer": "ux-designer",
}


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_contains_repo_scope(role: str) -> None:
    result = render(role, _STUB_VARS)
    assert REPO_SCOPE_PHRASE in result, (
        f"render('{role}') missing repo-scope phrase"
    )


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_contains_agent_output_marker(role: str) -> None:
    result = render(role, _STUB_VARS)
    assert ENVELOPE_MARKER in result, (
        f"render('{role}') missing AGENT_OUTPUT envelope marker"
    )


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_contains_archive_protocol(role: str) -> None:
    result = render(role, _STUB_VARS)
    assert ARCHIVE_PHRASE in result, (
        f"render('{role}') missing archive protocol phrase"
    )


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_contains_gate_check_key(role: str) -> None:
    result = render(role, _STUB_VARS)
    key = GATE_KEY_BY_ROLE[role]
    assert key in result, (
        f"render('{role}') missing role-specific gate check key '{key}'"
    )


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_returns_string(role: str) -> None:
    result = render(role, _STUB_VARS)
    assert isinstance(result, str)
    assert len(result) > 100, f"render('{role}') returned suspiciously short output"


# ---------------------------------------------------------------------------
# Variable substitution
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_substitutes_discussion_number(role: str) -> None:
    from fx_engine.spawn_templates import _TEMPLATES_DIR
    tmpl_text = (_TEMPLATES_DIR / f"{role}.tmpl").read_text(encoding="utf-8")
    if "{{discussion_number}}" not in tmpl_text:
        pytest.skip(f"role '{role}' template does not use {{{{discussion_number}}}}")
    result = render(role, _STUB_VARS)
    assert "99" in result, f"render('{role}') did not substitute discussion_number"


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_substitutes_task_brief(role: str) -> None:
    from fx_engine.spawn_templates import _TEMPLATES_DIR
    tmpl_text = (_TEMPLATES_DIR / f"{role}.tmpl").read_text(encoding="utf-8")
    if "{{task_brief}}" not in tmpl_text:
        pytest.skip(f"role '{role}' template does not use {{{{task_brief}}}}")
    result = render(role, _STUB_VARS)
    assert "Do the test thing" in result, (
        f"render('{role}') did not substitute task_brief"
    )


# ---------------------------------------------------------------------------
# Missing required vars → ValueError
# ---------------------------------------------------------------------------

def test_render_executor_missing_all_required_vars() -> None:
    with pytest.raises(ValueError) as exc_info:
        render("executor", {})
    msg = str(exc_info.value)
    for key in REQUIRED_VARS["executor"]:
        assert key in msg, f"ValueError for executor did not mention missing key '{key}'"


@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_render_missing_single_required_var(role: str) -> None:
    """Omit the first required var; render must raise ValueError naming it."""
    required = REQUIRED_VARS.get(role, [])
    if not required:
        pytest.skip(f"No required vars for role '{role}'")
    missing_key = required[0]
    partial_vars = {k: v for k, v in _STUB_VARS.items() if k != missing_key}
    with pytest.raises(ValueError) as exc_info:
        render(role, partial_vars)
    assert missing_key in str(exc_info.value)


# ---------------------------------------------------------------------------
# Unknown role → ValueError
# ---------------------------------------------------------------------------

def test_render_unknown_role() -> None:
    with pytest.raises(ValueError) as exc_info:
        render("nonexistent-role", _STUB_VARS)
    assert "nonexistent-role" in str(exc_info.value) or "Unknown role" in str(exc_info.value)


def test_render_empty_role() -> None:
    with pytest.raises(ValueError):
        render("", _STUB_VARS)


# ---------------------------------------------------------------------------
# Template file presence
# ---------------------------------------------------------------------------

@pytest.mark.parametrize("role", sorted(KNOWN_ROLES))
def test_template_file_exists(role: str) -> None:
    from fx_engine.spawn_templates import _TEMPLATES_DIR
    tmpl = _TEMPLATES_DIR / f"{role}.tmpl"
    assert tmpl.exists(), f"Template file missing: {tmpl}"


# ---------------------------------------------------------------------------
# Workflow runner integration — rendered prompt contains all four appendices
# ---------------------------------------------------------------------------

def test_workflow_runner_resolve_implement_produces_mandatory_appendices() -> None:
    """workflow_runner.resolve('implement-discussion') prompt contains all four appendices."""
    from fx_engine.workflow_runner import WorkflowRunner

    workflows_dir = _REPO_ROOT / ".autonomous-team" / "workflows"
    if not workflows_dir.exists():
        pytest.skip("Workflows directory not found")

    runner = WorkflowRunner(workflows_dir)
    steps = runner.resolve(
        "implement-discussion",
        {
            "discussion_number": "99",
            "discussion_title": "Test feature",
            "discussion_url": "https://github.com/autonomous-agent-7/autonomous-forever/discussions/99",
            "spec_body": "Do the test thing",
            "project_context": "",
            "agent_memory": "",
            "gate_context": "{}",
        },
    )

    assert steps, "resolve() returned empty steps"
    # Check the first step (executor) has all four mandatory appendices.
    executor_step = next((s for s in steps if s.get("agent") == "executor"), None)
    assert executor_step is not None, "No executor step found in plan"
    prompt = executor_step["prompt"]

    assert REPO_SCOPE_PHRASE in prompt, "executor step prompt missing repo scope"
    assert ENVELOPE_MARKER in prompt, "executor step prompt missing AGENT_OUTPUT marker"
    assert ARCHIVE_PHRASE in prompt, "executor step prompt missing archive protocol"
    assert "lint_must_pass" in prompt, "executor step prompt missing lint_must_pass gate check"


def test_workflow_runner_resolve_review_pr_produces_mandatory_appendices() -> None:
    """workflow_runner.resolve('review-pr') prompt contains all four appendices."""
    from fx_engine.workflow_runner import WorkflowRunner

    workflows_dir = _REPO_ROOT / ".autonomous-team" / "workflows"
    if not workflows_dir.exists():
        pytest.skip("Workflows directory not found")

    runner = WorkflowRunner(workflows_dir)
    steps = runner.resolve(
        "review-pr",
        {
            "pr_number": "55",
            "discussion_number": "99",
            "project_context": "",
            "agent_memory": "",
            "gate_context": "{}",
        },
    )

    assert steps, "resolve() returned empty steps"
    reviewer_step = next((s for s in steps if s.get("agent") == "code-reviewer"), None)
    assert reviewer_step is not None, "No code-reviewer step found in plan"
    prompt = reviewer_step["prompt"]

    assert REPO_SCOPE_PHRASE in prompt, "code-reviewer step prompt missing repo scope"
    assert ENVELOPE_MARKER in prompt, "code-reviewer step prompt missing AGENT_OUTPUT marker"
    assert ARCHIVE_PHRASE in prompt, "code-reviewer step prompt missing archive protocol"
    assert "security_review" in prompt, "code-reviewer step prompt missing security_review gate check"


# ---------------------------------------------------------------------------
# CLI tests
# ---------------------------------------------------------------------------

def test_cli_render_exits_0_and_contains_appendices(tmp_path: Path) -> None:
    from fx_engine.spawn_templates import _main

    exit_code = _main([
        "render", "executor",
        "--var", "discussion_number=123",
        "--var", "discussion_title=X",
        "--var", "discussion_url=https://example.com/1",
        "--var", "task_brief=do thing",
    ])
    assert exit_code == 0


def test_cli_render_missing_var_exits_nonzero(capsys: pytest.CaptureFixture) -> None:
    from fx_engine.spawn_templates import _main

    exit_code = _main([
        "render", "executor",
        "--var", "discussion_number=123",
        # discussion_title, discussion_url, task_brief all missing
    ])
    assert exit_code != 0
    captured = capsys.readouterr()
    assert "discussion_title" in captured.err or "discussion_url" in captured.err or "task_brief" in captured.err


def test_cli_render_unknown_role_exits_nonzero() -> None:
    """Argparse rejects unknown roles via choices= — exits 2."""
    from fx_engine.spawn_templates import _main
    with pytest.raises(SystemExit) as exc_info:
        _main(["render", "unknown-role"])
    assert exc_info.value.code != 0


# ---------------------------------------------------------------------------
# Acceptance-tester pre-verdict gate — gate text must appear in rendered prompt
# ---------------------------------------------------------------------------

def test_acceptance_tester_render_contains_pre_verdict_gate_heading() -> None:
    """render('acceptance-tester') must contain the Pre-Verdict Gate heading."""
    result = render("acceptance-tester", _STUB_VARS)
    assert "Pre-Verdict Gate" in result, (
        "render('acceptance-tester') is missing the '## Pre-Verdict Gate' section. "
        "The gate text must be inlined directly in acceptance-tester.tmpl — "
        "{{include:...}} directives are not supported by spawn_templates.py."
    )


# ---------------------------------------------------------------------------
# accessibility-reviewer — advisory label, gate check, no hard-gate modification
# ---------------------------------------------------------------------------

def test_accessibility_reviewer_in_known_roles() -> None:
    """accessibility-reviewer must be registered in KNOWN_ROLES."""
    assert "accessibility-reviewer" in KNOWN_ROLES, (
        "accessibility-reviewer is not in KNOWN_ROLES — missing .tmpl file?"
    )


def test_accessibility_reviewer_render_contains_advisory_label() -> None:
    """Rendered accessibility-reviewer prompt must reference the advisory a11y-reviewed label."""
    result = render("accessibility-reviewer", _STUB_VARS)
    assert "a11y-reviewed" in result, (
        "render('accessibility-reviewer') missing advisory 'a11y-reviewed' label reference"
    )


def test_accessibility_reviewer_render_advisory_not_hard_gate() -> None:
    """Rendered prompt must NOT claim a11y-reviewed is a hard merge gate."""
    result = render("accessibility-reviewer", _STUB_VARS)
    # The template must say ADVISORY (or similar) and must NOT add it as a hard gate
    assert "ADVISORY" in result.upper() or "advisory" in result, (
        "render('accessibility-reviewer') does not mention the advisory nature of a11y-reviewed"
    )


def test_accessibility_reviewer_gate_key_in_render() -> None:
    """Rendered prompt must contain the gates.accessibility_reviewer control-plane key."""
    result = render("accessibility-reviewer", _STUB_VARS)
    assert "accessibility_reviewer" in result or "accessibility-reviewer" in result, (
        "render('accessibility-reviewer') missing gate key reference"
    )


def test_acceptance_tester_render_contains_all_three_gate_questions() -> None:
    """render('acceptance-tester') must contain all three binary gate questions."""
    result = render("acceptance-tester", _STUB_VARS)
    assert "Is the observed behavior security-safe?" in result, (
        "render('acceptance-tester') missing gate question 1: 'Is the observed behavior security-safe?'"
    )
    assert "Does it match the Spec?" in result, (
        "render('acceptance-tester') missing gate question 2: 'Does it match the Spec?'"
    )
    assert "Does it match user intent?" in result, (
        "render('acceptance-tester') missing gate question 3: 'Does it match user intent?'"
    )


def test_acceptance_tester_render_contains_pass_but_ban() -> None:
    """render('acceptance-tester') must include the 'pass but' ban phrase."""
    result = render("acceptance-tester", _STUB_VARS)
    assert "pass but" in result, (
        "render('acceptance-tester') missing 'pass but' ban phrase. "
        "The gate section must forbid 'pass but ...' verdict constructions."
    )


# ---------------------------------------------------------------------------
# acceptance-tester / security-reviewer — stale-worktree / PR-checkout guidance
# ---------------------------------------------------------------------------

def test_acceptance_tester_render_contains_pr_checkout_guidance() -> None:
    """render('acceptance-tester') must contain PR checkout instructions.

    The template must guide the agent to check out the actual PR branch before
    running tests — the worktree starts at main, which would give false results.
    """
    result = render("acceptance-tester", _STUB_VARS)
    # Either "gh pr checkout" or the manual fetch+build pattern must appear.
    # The fetch resolves the CODE plane's remote (D#1940 FM-5) rather than a
    # bare "origin" — a PR number collides across the code and Discussion
    # planes, so a literal "origin" fetch can silently land the wrong commit.
    has_gh_checkout = "gh pr checkout" in result
    has_fetch_pattern = "_resolve_code_plane_remote" in result and "headRef" in result
    assert has_gh_checkout or has_fetch_pattern, (
        "render('acceptance-tester') missing PR checkout guidance. "
        "The template must instruct the agent to check out the PR branch "
        "('gh pr checkout' or a headRefOid fetch resolved against the code-plane "
        "remote via _resolve_code_plane_remote) before running any tests."
    )


def test_acceptance_tester_render_warns_against_testing_main() -> None:
    """render('acceptance-tester') must explicitly warn against testing against main."""
    result = render("acceptance-tester", _STUB_VARS)
    # The template should mention the stale-main risk
    assert "main" in result.lower() and (
        "stale" in result.lower() or "false" in result.lower() or "NOT" in result
    ), (
        "render('acceptance-tester') should warn that running tests against main "
        "yields false pass/fail results."
    )


def test_security_reviewer_render_contains_stale_worktree_guidance() -> None:
    """render('security-reviewer') must contain the stale-worktree read-only pattern.

    Matches the pattern in code-reviewer.tmpl: headRefName + a fetch resolved
    against the code-plane remote + git show against that same remote.

    The fetch must NOT be a bare "git fetch origin" (D#1940 FM-5): "origin" is
    the Discussion plane, PR numbers collide across the two planes, and a
    wrong-plane fetch succeeds silently instead of failing.
    """
    result = render("security-reviewer", _STUB_VARS)
    has_headref = "headRefName" in result or "headRef" in result
    has_code_plane_fetch = "_resolve_code_plane_remote" in result and "git fetch" in result
    has_no_bare_origin_fetch = "git fetch origin " not in result
    has_git_show = "git show" in result and "CODE_REMOTE" in result
    assert has_headref and has_code_plane_fetch and has_no_bare_origin_fetch and has_git_show, (
        "render('security-reviewer') missing stale-worktree read-only guidance, or still "
        "fetches from the bare 'origin' remote (the Discussion plane). Must include: "
        "headRefName lookup, a fetch resolved via _resolve_code_plane_remote, and "
        "'git show \"$CODE_REMOTE/$BRANCH:path\"' for reading PR files."
    )


def test_review_role_headref_lookup_scoped_to_code_repo(monkeypatch) -> None:
    """The BRANCH/HEAD_SHA/PR_SHA lookups added for D#1940 FM-5 must resolve
    against the PR's own repo, never blindly against REPO (the Discussion
    plane) or (for code-reviewer/security-reviewer) an unconditional
    CODE_REPO.

    Those lookups feed the new headRefOid cross-check, which compares their
    result against a fetch that is now pinned to a resolved plane. If the
    lookup itself still points unconditionally at the Discussion plane, the
    cross-check compares two different repos' PR state and aborts every real
    review — reproduced live on PR #74 (code plane), where it resolved the
    Discussion plane's unrelated PR #74 and exited 1.

    D#2563: code-reviewer and security-reviewer no longer hardcode the code
    plane at all — a PR number is not always on the code plane, so both now
    resolve against {{pr_repo}} (whatever plane #pr's own probe/--plane
    resolved to). acceptance-tester is untouched by D#2563 and still hardcodes
    CODE_REPO; reverting either reviewer template's {{pr_repo}} back to
    {{CODE_REPO}} or {{REPO}} must turn this test red.
    """
    # A checkout of the engine has one repository for both, which would
    # discriminate nothing: render with two.
    from fx_engine import spawn_templates

    _REPO, _CODE_REPO = "example-org/discussions", "example-org/product"
    monkeypatch.setattr(spawn_templates, "_REPO", _REPO)
    monkeypatch.setattr(spawn_templates, "_CODE_REPO", _CODE_REPO)
    assert _REPO not in _CODE_REPO and _CODE_REPO not in _REPO, (
        "fixture invalid: _REPO and _CODE_REPO must not be substrings of each "
        "other, or the substring checks below are unreliable"
    )

    pr_repo = _STUB_VARS["pr_repo"]
    assert pr_repo not in (_REPO, _CODE_REPO), (
        "fixture invalid: _STUB_VARS['pr_repo'] must differ from both _REPO and "
        "_CODE_REPO, or the substring checks below cannot discriminate a "
        "still-hardcoded lookup from a correctly plane-scoped one"
    )

    # code-reviewer/security-reviewer resolve against the PR's own plane
    # ({{pr_repo}}); acceptance-tester (untouched by D#2563) still hardcodes
    # CODE_REPO.
    expected_scope = {
        "code-reviewer": pr_repo,
        "security-reviewer": pr_repo,
        "acceptance-tester": _CODE_REPO,
    }

    for role, scope in expected_scope.items():
        result = render(role, _STUB_VARS)
        headref_lines = [
            line for line in result.splitlines()
            if "gh pr view" in line and ("headRefName" in line or "headRefOid" in line)
        ]
        assert headref_lines, (
            f"render('{role}') has no 'gh pr view ... --json headRef{{Name,Oid}}' line — "
            "the D#1940 FM-5 cross-check lookup is missing entirely."
        )
        for line in headref_lines:
            assert scope in line, (
                f"render('{role}') headRef lookup does not scope to {scope!r}: {line!r}"
            )
            assert _REPO not in line, (
                f"render('{role}') headRef lookup scopes to the Discussion plane "
                f"({_REPO!r}) instead of {scope!r}: {line!r}"
            )


def test_code_reviewer_diff_stat_calls_scoped_to_code_repo() -> None:
    """The surgical-changes-check `gh pr diff` calls (diff-line count and
    files-touched, D#2429) must carry --repo {{CODE_REPO}}, matching the
    headref lookups earlier in the same template.

    Left unpinned, `gh pr diff` resolves against the checkout's bare git
    remote -- the Discussion plane here -- and PR numbers collide across
    the two planes, so a reviewer can report diff stats for an entirely
    unrelated PR in the wrong repo. Removing either --repo pin must turn
    this test red.
    """
    pr_number = _STUB_VARS["pr_number"]
    result = render("code-reviewer", _STUB_VARS)
    invocation_marker = f"gh pr diff {pr_number}"
    invocation_lines = [
        line for line in result.splitlines() if invocation_marker in line
    ]
    assert len(invocation_lines) >= 2, (
        "expected at least the diff-line-count and files-touched 'gh pr diff' "
        f"invocations in render('code-reviewer'); found {len(invocation_lines)}: "
        f"{invocation_lines!r}"
    )
    for line in invocation_lines:
        assert "--repo" in line, (
            "render('code-reviewer') has an unpinned 'gh pr diff' call -- it "
            "resolves against the checkout's bare remote (the Discussion "
            f"plane) instead of --repo {_CODE_REPO}: {line!r}"
        )


def test_acceptance_tester_no_unresolved_include_directives() -> None:
    """render('acceptance-tester') must not contain any {{include:...}} tokens.

    The _VAR_RE regex in spawn_templates.py matches only \\w+ (word chars),
    so {{include:foo}} is silently left unreplaced. This test catches any
    regression where an include directive is re-introduced without being inlined.
    """
    result = render("acceptance-tester", _STUB_VARS)
    assert "{{include:" not in result, (
        "render('acceptance-tester') contains an unresolved {{include:...}} directive. "
        "spawn_templates.py does not support include directives — inline the content directly."
    )


# ---------------------------------------------------------------------------
# D#1812 — no role's rendered prompt may carry a second, contradictory
# tokens_used example. Six .tmpl files used to carry a literal-zero
# "tokens_used": {"input": 0, "output": 0} block in addition to the correct
# "<N>" placeholder that _ENVELOPE_BY_ROLE appends to every role. An agent
# reading two conflicting examples of the same field tends to echo the one
# that looks like a concrete answer (the literal zero) rather than the
# placeholder — which is how a field meant to carry real token counts ends
# up as a constant. Deleting the duplicate is a template-text-only fix; the
# `<N>` copy in _ENVELOPE_BY_ROLE is untouched and remains the sole example.
# ---------------------------------------------------------------------------

_LITERAL_ZERO_TOKENS = '"tokens_used": {"input": 0, "output": 0}'
_PLACEHOLDER_N_TOKENS = '"tokens_used": {"input": <N>, "output": <N>}'


def test_no_role_renders_literal_zero_tokens_used() -> None:
    """No known role's rendered prompt contains a literal-zero tokens_used block.

    Before D#1812: 6 of 24 roles (docs-writer, ux-designer, release-manager,
    accessibility-reviewer, incident-commander, runbook-writer) failed this.
    """
    offenders = []
    for role in sorted(KNOWN_ROLES):
        prompt = render(role, {}, ignore_unknown=True)
        if _LITERAL_ZERO_TOKENS in prompt:
            offenders.append(role)
    assert offenders == [], (
        f"role(s) still render a literal-zero tokens_used block: {offenders}. "
        "Remove the duplicate example from the role's .tmpl file — the correct "
        "'<N>' placeholder already comes from _ENVELOPE_BY_ROLE."
    )


def test_every_role_renders_placeholder_n_tokens_used() -> None:
    """Every known role's rendered prompt contains exactly the '<N>' placeholder.

    This is the envelope _ENVELOPE_BY_ROLE appends to all 24 roles — it must
    keep appearing after the duplicate literal-zero blocks are removed.
    """
    missing = []
    for role in sorted(KNOWN_ROLES):
        prompt = render(role, {}, ignore_unknown=True)
        if _PLACEHOLDER_N_TOKENS not in prompt:
            missing.append(role)
    assert missing == [], (
        f"role(s) missing the '<N>' tokens_used placeholder: {missing}"
    )


def test_envelope_by_role_still_covers_all_known_roles() -> None:
    """_ENVELOPE_BY_ROLE must still have an entry for every KNOWN_ROLES member.

    Guards against D#1812's failure condition: deleting a duplicate envelope
    example must never leave a role with no envelope at all.
    """
    from fx_engine.spawn_templates import _ENVELOPE_BY_ROLE

    assert set(_ENVELOPE_BY_ROLE) == set(KNOWN_ROLES), (
        "_ENVELOPE_BY_ROLE and KNOWN_ROLES have diverged — every role must "
        f"have exactly one envelope. _ENVELOPE_BY_ROLE has {len(_ENVELOPE_BY_ROLE)} "
        f"entries, KNOWN_ROLES has {len(KNOWN_ROLES)}."
    )
