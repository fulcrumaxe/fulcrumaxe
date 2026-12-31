"""tests/test_pr_link_policy_refs.py — D#2401: rule 1 of
scripts/ci/pr-link-policy.sh accepts an advancing Discussion reference
(Refs/Part of/Towards D#N), not only a closing one, and
scripts/lib/resolve-pr-discussion.sh resolves the same forms.

WHY THIS EXISTS

The old rule 1 only accepted Closes/Resolves/Fixes D#N, so a PR that only
advances a multi-PR Discussion had no honest way to cite it — close early and
lie, invent a Discussion to close, or leave the real PR unreviewable. The
gate's own header explains rule 1 exists for provenance (a public PR must
name its Discussion, and must not leak one by URL), not for closure, and a
`Refs D#N` line satisfies that exactly as well as `Closes D#N` does. Whether a
Discussion actually closes is decided elsewhere, after merge, by
`discussion_close_decision` reading `planned_prs` — unaffected by this change.

Two things must move together, or a green CI check becomes an unmergeable PR:
`pr-link-policy.sh` (the CI gate) and `resolve-pr-discussion.sh` (what
`merge-and-hook.sh`'s HG-7 check uses to find the Discussion when
`--discussion` isn't passed explicitly). Both are covered here.

The one hazard both files must resist: `Refs #123` (bare, no `D`) must NOT
resolve as Discussion 123. A bare `#N` is an ordinary PR/Issue cross-reference
on the code plane. The advancing verbs are therefore restricted to the `D#`
form only; the pre-existing closing verbs keep their `(D#|#)` leniency
unchanged (an Issue closed via `Closes #N` still works).
"""

from __future__ import annotations

import os
import stat
import subprocess
import textwrap
from pathlib import Path

import pytest

_REPO_ROOT = Path(__file__).resolve().parent.parent
_PR_LINK_POLICY = _REPO_ROOT / "scripts" / "ci" / "pr-link-policy.sh"
_RESOLVE_PR_DISCUSSION = _REPO_ROOT / "scripts" / "lib" / "resolve-pr-discussion.sh"

_TIMEOUT = 30


def _run_link_policy(body: str, owner: str = "testowner") -> subprocess.CompletedProcess:
    env = dict(os.environ)
    env["PR_BODY"] = body
    env["PR_LINK_POLICY_CODE_OWNER"] = owner
    # Never let a real CI/local owner source leak in and change which owner
    # rule 2 compares against — this suite is about rule 1.
    env.pop("GITHUB_REPOSITORY", None)
    return subprocess.run(
        ["bash", str(_PR_LINK_POLICY)],
        env=env,
        capture_output=True,
        text=True,
        timeout=_TIMEOUT,
    )


# ---------------------------------------------------------------------------
# scripts/ci/pr-link-policy.sh — rule 1
# ---------------------------------------------------------------------------

CLOSING_STILL_PASS = [
    "Closes D#2348",
    "resolves D#7 in the body",
    "Fixes D#1",
]

ADVANCING_NOW_PASS = [
    "Refs D#2401",
    "refs D#2401",
    "Part of D#2401",
    "part of D#2401",
    "Towards D#2401",
    "towards D#2401",
]

STILL_FAIL = [
    "",
    "No reference at all.",
    "Closes #2348",  # Issue form, no D — unchanged
    "Closes D#",
    "closes d#2348",  # lowercase d — unchanged
    "Refs #2401",  # bare, no D — the D#2401 hazard case
    "refs #2401",
    "Part of #2401",
    "Towards #2401",
]


@pytest.mark.parametrize("body", CLOSING_STILL_PASS)
def test_closing_reference_still_passes(body: str) -> None:
    result = _run_link_policy(body)
    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.parametrize("body", ADVANCING_NOW_PASS)
def test_advancing_reference_now_passes(body: str) -> None:
    """Spec item 2 — the core mutation-shaped case (D#2401)."""
    result = _run_link_policy(body)
    assert result.returncode == 0, result.stdout + result.stderr


@pytest.mark.parametrize("body", STILL_FAIL)
def test_no_valid_reference_still_fails(body: str) -> None:
    """Spec items 4, 5, 6 — no reference, Issue-form closes, lowercase d#,
    and the bare 'Refs #N' hazard case must all still fail rule 1."""
    result = _run_link_policy(body)
    assert result.returncode != 0, result.stdout + result.stderr
    assert "no Discussion reference" in result.stdout


def test_bare_refs_hash_is_explicitly_the_hazard_case() -> None:
    """Spec item 6, called out on its own: this is the case a careless fix
    (merging ADVANCES_RE into CLOSES_RE's (D#|#) alternation) breaks."""
    result = _run_link_policy("Refs #2401")
    assert result.returncode != 0, result.stdout + result.stderr


def test_rule2_foreign_owner_url_unaffected() -> None:
    """Spec item 10 — rule 2 must still fire regardless of which rule-1 verb
    is present, and the self-test (which exercises rule 2 in both directions
    on every invocation) must still report success."""
    result = _run_link_policy(
        "Refs D#2401\n\nSee https://github.com/some-other-owner/repo",
        owner="testowner",
    )
    assert result.returncode != 0
    assert "foreign-owner" in result.stdout.lower() or "github.com URL" in result.stdout
    # The self-test always runs first; if it printed a SELF-TEST FAIL line,
    # rule 2 (or rule 1) stopped discriminating and this run proves nothing.
    assert "SELF-TEST FAIL" not in result.stdout
    assert "SELF-TEST FAIL" not in result.stderr


def test_self_test_always_reports_success_on_a_passing_run() -> None:
    result = _run_link_policy("Refs D#2401")
    assert "self-test: both rules assert in both directions" in result.stdout
    assert "SELF-TEST FAIL" not in result.stdout


# ---------------------------------------------------------------------------
# A project's own settings: pr-link-policy.local next to the script.
# ---------------------------------------------------------------------------

_RUN = "123e4567-e89b-42d3-a456-426614174000"
_APP = {"PR_AUTHOR_LOGIN": "example-app[bot]", "PR_AUTHOR_TYPE": "Bot", "PR_HEAD_REF": "fx/p-" + _RUN}
_TWIN = "Refs D#1\nhttps://github.com/testowner/planning/discussions/3"


def _with_settings(tmp_path: Path, settings: str | None, body: str, **extra: str) -> int:
    script = tmp_path / "scripts" / "ci" / "pr-link-policy.sh"
    script.parent.mkdir(parents=True, exist_ok=True)
    script.write_text(_PR_LINK_POLICY.read_text())
    if settings is not None:
        (script.parent / "pr-link-policy.local").write_text(settings)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("PR_", "GITHUB_"))}
    env.update(PR_BODY=body, GITHUB_REPOSITORY="testowner/product", **extra)
    return subprocess.run(["bash", str(script)], env=env, capture_output=True, text=True, timeout=_TIMEOUT).returncode


def test_without_settings_another_repo_of_the_owner_passes(tmp_path: Path) -> None:
    assert _with_settings(tmp_path, None, _TWIN) == 0


@pytest.mark.parametrize(
    "settings,body,code",
    [
        ("# repo names count\n", _TWIN, 1),
        ("# repo names count\n", "Refs D#1\nhttps://github.com/TestOwner/Product/pull/2", 0),
        ("allow_repo testowner/planning\n", _TWIN, 0),
        ("allow_repo testowner/planning\n", "Refs D#1 github.com/elsewhere/planning", 1),
        ("allow_repo planning\n", "Refs D#1", 1),
        ("allow_repos testowner/planning\n", "Refs D#1", 1),
    ],
)
def test_settings_compare_repo_names(tmp_path: Path, settings: str, body: str, code: int) -> None:
    assert _with_settings(tmp_path, settings, body) == code


@pytest.mark.parametrize(
    "change,code",
    [
        ({}, 0),
        ({"PR_AUTHOR_LOGIN": "someone"}, 1),
        ({"PR_AUTHOR_TYPE": "User"}, 1),
        ({"PR_HEAD_REF": "feature/x"}, 1),
    ],
)
def test_a_named_apps_run_stands_in_for_a_reference(tmp_path: Path, change: dict, code: int) -> None:
    settings = "app_login example-app[bot]\n"
    assert _with_settings(tmp_path, settings, "Run: " + _RUN, **{**_APP, **change}) == code


@pytest.mark.parametrize(
    "link",
    [
        "testowner/planning#3",
        "testowner/planning@0123abc",
        "git@github.com:testowner/planning",
        "https://api.github.com/repos/testowner/planning/issues/3",
        "https://raw.githubusercontent.com/testowner/planning/main/x",
        "https://github.dev/testowner/planning",
        "https://github.com:443/testowner/planning",
        "https://github.com/testowner/product/../planning",
        "https://github.com/testowner/%70lanning",
    ],
)
def test_other_spellings_of_a_link_are_links(tmp_path: Path, link: str) -> None:
    body = "Refs D#1\nsee " + link
    assert _with_settings(tmp_path, "# repo names count\n", body) == 1
    assert _with_settings(tmp_path / "none", None, "Refs D#1\nsee testowner/planning#3") == 0


def test_own_repo_and_outside_references_still_pass(tmp_path: Path) -> None:
    body = (
        "Refs D#1\ntestowner/product#4 other/thing#2 @testowner/pkg@1.2.3\n"
        "https://github.com/testowner/product/compare/main...next?q=a%20b"
    )
    assert _with_settings(tmp_path, "# repo names count\n", body) == 0


@pytest.mark.parametrize("in_pr", ["allow_repo testowner/planning\n", None])
def test_the_base_commits_settings_count_too(tmp_path: Path, in_pr: str | None) -> None:
    def git(*args: str) -> str:
        cmd = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-C", str(tmp_path), *args]
        return subprocess.run(cmd, capture_output=True, text=True, check=True, timeout=_TIMEOUT).stdout.strip()

    local = tmp_path / "scripts" / "ci" / "pr-link-policy.local"
    local.parent.mkdir(parents=True)
    local.write_text("# repo names count\n")
    git("init", "-q")
    git("add", "scripts")
    git("commit", "-qm", "base")
    local.unlink()
    assert _with_settings(tmp_path, in_pr, _TWIN, PR_BASE_SHA=git("rev-parse", "HEAD")) == 1


def test_an_app_the_pr_itself_names_does_not_count_yet(tmp_path: Path) -> None:
    subprocess.run(["git", "init", "-q", str(tmp_path)], check=True, timeout=_TIMEOUT)
    subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-C", str(tmp_path),
         "commit", "-qm", "base", "--allow-empty"],
        check=True, timeout=_TIMEOUT,
    )
    head = subprocess.run(
        ["git", "-C", str(tmp_path), "rev-parse", "HEAD"], capture_output=True, text=True, check=True, timeout=_TIMEOUT
    ).stdout.strip()
    settings = "app_login example-app[bot]\n"
    assert _with_settings(tmp_path, settings, "Run: " + _RUN, PR_BASE_SHA=head, **_APP) == 1


def test_no_app_is_trusted_unless_named(tmp_path: Path) -> None:
    assert _with_settings(tmp_path, None, "Run: " + _RUN, **_APP) == 1


# ---------------------------------------------------------------------------
# scripts/lib/resolve-pr-discussion.sh — resolve_pr_discussion()
#
# gh is stubbed: `gh pr view ... --json body` returns STUB_PR_BODY, and
# `gh api graphql ... discussion(number:N) { id }` always returns a valid id
# (the fixture only exercises the raw_nums extraction, not GraphQL
# validation — that half is covered by tests/test_resolve_pr_discussion.sh).
# ---------------------------------------------------------------------------

_GH_STUB = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    ARGS="$*"
    if [[ "$ARGS" == *"--json body"* ]]; then
      printf '%s' "${STUB_PR_BODY:-}"
      exit 0
    fi
    if [[ "$ARGS" == *"graphql"* && "$ARGS" == *"discussion(number:"* ]]; then
      echo "D_kwDOFakeDiscussionId"
      exit 0
    fi
    echo "unexpected gh call in test stub: $ARGS" >&2
    exit 1
    """
)


@pytest.fixture()
def gh_stub(tmp_path: Path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    gh_path = bin_dir / "gh"
    gh_path.write_text(_GH_STUB)
    mode = gh_path.stat().st_mode
    gh_path.chmod(mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)
    return bin_dir


def _resolve(gh_stub_dir: Path, pr_body: str) -> subprocess.CompletedProcess:
    env = dict(os.environ)
    env["PATH"] = f"{gh_stub_dir}:{env['PATH']}"
    env["STUB_PR_BODY"] = pr_body
    script = (
        f'source "{_RESOLVE_PR_DISCUSSION}"; '
        'resolve_pr_discussion 99 "owner/code" "owner/disc"'
    )
    return subprocess.run(
        ["bash", "-c", script],
        env=env,
        capture_output=True,
        text=True,
        timeout=_TIMEOUT,
    )


def test_resolve_refs_d_hash_returns_the_number(gh_stub: Path) -> None:
    """Spec item 7, case 1: 'Refs D#2401' alone resolves to 2401."""
    result = _resolve(gh_stub, "Refs D#2401")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "2401"


def test_resolve_bare_refs_hash_returns_nothing(gh_stub: Path) -> None:
    """Spec item 7, case 2: 'Refs #2401' (no D) resolves to empty — the
    D#2401 hazard case, checked directly in the resolver too, not just the
    CI gate."""
    result = _resolve(gh_stub, "Refs #2401")
    assert result.returncode != 0
    assert result.stdout.strip() == ""


def test_resolve_closes_hash_unchanged(gh_stub: Path) -> None:
    """Spec item 7, case 3: 'Closes #2401' (Issue-style, no D) still resolves
    to 2401 — the pre-existing closing-verb (D#|#) leniency is untouched."""
    result = _resolve(gh_stub, "Closes #2401")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "2401"


@pytest.mark.parametrize(
    "verb",
    ["Refs", "refs", "Part of", "part of", "Towards", "towards"],
)
def test_resolve_all_advancing_verbs_in_d_form(gh_stub: Path, verb: str) -> None:
    result = _resolve(gh_stub, f"{verb} D#2401")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "2401"


def test_resolve_prefers_closing_over_advancing_when_both_present(gh_stub: Path) -> None:
    """A body citing two different Discussions — one via a closing verb, one
    via an advancing verb — resolves to the closing one, per the resolver's
    documented preference order."""
    result = _resolve(gh_stub, "Refs D#1111\n\nCloses D#2222")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "2222"
