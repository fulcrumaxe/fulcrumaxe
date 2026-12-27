"""tests/test_gate_label_drift.py — D#1958: pin the merge-gate label vocabulary.

CLAUDE.md, the role `.md` files, and the spawn `.tmpl` files are prose read by
an LLM, not code that imports a shared constant — so nothing forces them to
agree with the labels `scripts/loop-phased-step5.sh` actually reads. This
file is the drift guard. It exists because the obvious way to write it is a
can't-fail test: `grep -q security-passed scripts/loop-phased-step5.sh`
PASSES on the pre-fix tree because the string appears on two comment lines.
Every rule below is built to have a real, executed failure path — proved by
a paired negative-fixture test, not a comment claiming immunity.

Five rules:
  Rule 1 (test_extraction_count) — the CLAUDE.md label-bullet extraction
          itself is asserted against a checked-in expected SET, not just a
          count (which drifts every time a bullet is added or removed and
          then only reports a number) and not just a property of whatever
          comes back (>= 0 would pass on an empty list).
  Rule 2 (test_call_site_labels_match_real_script) — the loop script's gate
          labels are extracted by matching `_has_label "$PR_NUM" "<label>"`
          call sites, never by grepping the label string anywhere in the
          file. See test_comment_line_is_not_a_call_site for the trap this
          avoids.
  Rule 3 (test_call_site_labels_are_named_or_allowlisted) — every call-site
          label the loop reads is either named in CLAUDE.md's list or on an
          explicit, reasoned allowlist.
  Rule 4 (test_applied_labels_are_all_known) — every label literal a role
          `.md` or spawn `.tmpl` applies via `gh ... --add-label` or the
          `apply_label` helper (`scripts/lib/gh-label.sh`) is a label
          something downstream (the gate, the NACK list, the sweep script,
          or APPLIED_LABEL_ALLOWLIST with a stated reason) actually reads.
          D#2389: the extractor originally matched the
          `gh api ... -f labels[]="<x>"` syntax; the cards moved to
          `--add-label` / `apply_label` and the extractor was never updated,
          so it silently matched nothing — see _extract_applied_labels.
          D#2015: needs-boss is applied to Issues, not PRs, so it is never
          read by the (PR-only) merge gate — APPLIED_LABEL_ALLOWLIST states
          that explicitly rather than relying on it merely being present,
          incidentally, in the sweep script's known-label list.
  Rule 5 (test_gate_labels_are_all_created_by_bootstrap) — D#1910: every
          label the loop reads at a `_has_label` call site must also be
          created by `scripts/bootstrap-github-labels.sh`. Rules 1-4 all
          check documentation/application consistency; none of them had
          label *creation* as an input, so this guard stayed green on a
          fresh-adopter tree where the merge gate blocks on a label that
          bootstrap never creates. See test_bootstrap_missing_label_fixture_
          fails for the non-vacuity proof.
"""
from __future__ import annotations

import re
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]

CLAUDE_MD = REPO_ROOT / "CLAUDE.md"
LOOP_SCRIPT = REPO_ROOT / "scripts" / "loop-phased-step5.sh"
# D#2455: the NACK array both merge paths read.
NACK_LABELS_LIB = REPO_ROOT / "scripts" / "lib" / "merge-gate-labels.sh"
SWEEP_SCRIPT = REPO_ROOT / "scripts" / "sweep-stuck-prs.sh"
AGENTS_DIR = REPO_ROOT / ".claude" / "agents"
SPAWN_TEMPLATES_DIR = REPO_ROOT / "fx_engine" / "spawn_templates"
BOOTSTRAP_SCRIPT = REPO_ROOT / "scripts" / "bootstrap-github-labels.sh"

# Rule 1: the exact set of label bullets CLAUDE.md's Merge Gate Protocol
# section is expected to list. A count alone (`== N`) drifts every time a
# bullet is added or removed and only reports a number moved; a set
# comparison names the bullet that changed.
EXPECTED_MERGE_GATE_BULLETS = {
    "code-review-passed",
    "security-review-passed",
    "browser-test-passed",
    "acceptance-passed",
}

# Rule 3 allowlist: call-site labels the loop reads that are conditional or
# gate-off-by-default, and therefore legitimately absent from CLAUDE.md's
# bullet list of the headline labels. Each entry states why.
CALL_SITE_ALLOWLIST = {
    "browser-test-passed": "dashboard-conditional — only required for PRs that touch the dashboard",
    "debater-confirmed": "gate off by default (gates.debater_pass=false)",
}

EXPECTED_CALL_SITE_LABELS = {
    "browser-test-passed",
    "code-review-passed",
    "debater-confirmed",
    "security-review-passed",
}

# Rule 4 allowlist: applied labels that reach an Issue rather than a PR, and
# are therefore never read by the (PR-only) merge gate. needs-boss already
# passes test_applied_labels_are_all_known via the sweep script's
# _KNOWN_LABELS, so this entry is not load-bearing for that check — it
# exists so the reason is stated explicitly and findable by grep, same
# discipline as CALL_SITE_ALLOWLIST above (D#2015).
APPLIED_LABEL_ALLOWLIST = {
    "needs-boss": "applied to an Issue, not a PR — never read by the merge gate",
}

# D#2389: re-derived from the tree — no role .md or spawn .tmpl file used the
# `-f labels[]=` syntax this used to match (grep found zero occurrences), so
# _extract_applied_labels was silently returning an empty set. The current
# label-application syntax is `gh ... --add-label <label>` and the
# `apply_label <n> <label>` helper (scripts/lib/gh-label.sh). Matching both,
# across every .claude/agents/*.md and fx_engine/spawn_templates/*.tmpl file,
# gives this checked-in set. A count alone drifts every time a label is added
# or removed and only reports a number moved; this reports which literal.
EXPECTED_APPLIED_LABELS = {
    "a11y-reviewed",
    "acceptance-failed",
    "acceptance-passed",
    "bug",
    "code-review-needs-fix",
    "code-review-passed",
    "enhancement",
    "needs-boss",
    "security-needs-fix",
    "security-review-passed",
    "verification-substance-absent",
}


# ---------------------------------------------------------------------------
# Extraction helpers — these are the mechanism under test. Each is exercised
# against both real repo files (drift checks) and hand-built fixtures (trap
# / non-vacuity checks).
# ---------------------------------------------------------------------------


def _extract_merge_gate_bullets(claude_md_text: str) -> list[str]:
    """Extract the backtick-quoted label bullets under CLAUDE.md's
    '## Merge Gate Protocol' -> 'Default (loop auto-merge)' paragraph.

    Narrow on purpose: only `- \\`label-name\\`` lines immediately following
    that paragraph, up to the first blank line. Rule 1 asserts the *count*
    this returns, not just a property of it — a fixture whose fence holds 2
    entries must make the count check fail (test_extraction_count_fixture_
    with_two_entries_fails).
    """
    m = re.search(r"## Merge Gate Protocol\n\n(.*?)\n\n", claude_md_text, re.DOTALL)
    assert m, "CLAUDE.md must have a '## Merge Gate Protocol' section"
    section = m.group(1)
    return re.findall(r"^- `([a-z0-9-]+)`", section, re.MULTILINE)


def _extract_has_label_call_sites(loop_script_text: str) -> set[str]:
    """Rule 2: match `_has_label "$PR_NUM" "<label>"` call sites only.

    This is deliberately NOT `grep -q <label>` against the whole file — that
    also matches comment lines, which is the exact defect D#1958 exists to
    catch: `security-passed` appears on two comment lines in the real
    script and would make a naive grep pass on the unfixed tree.
    """
    return set(re.findall(r'_has_label\s+"\$PR_NUM"\s+"([a-z0-9-]+)"', loop_script_text))


def _extract_nack_labels(nack_source_text: str) -> set[str]:
    """The NACK array's labels.

    D#2455 moved the array out of the loop script into
    scripts/lib/merge-gate-labels.sh, so that both merge paths read one
    definition. The extraction is unchanged; it is pointed at the file that
    now holds the array, and accepts either name so the negative fixture below
    keeps exercising the mechanism rather than the file layout.
    """
    m = re.search(r"(?:_NACK_LABELS|MERGE_GATE_NACK_LABELS)=\((.*?)\)", nack_source_text, re.DOTALL)
    assert m, "the NACK label array must be defined in scripts/lib/merge-gate-labels.sh"
    return set(re.findall(r'"([a-zA-Z0-9_-]+)"', m.group(1)))


def _extract_known_labels(sweep_script_text: str) -> set[str]:
    m = re.search(r"_KNOWN_LABELS=\((.*?)\)", sweep_script_text, re.DOTALL)
    assert m, "scripts/sweep-stuck-prs.sh must define _KNOWN_LABELS"
    return set(re.findall(r'"([^"]+)"', m.group(1)))


def _extract_applied_labels(text: str) -> set[str]:
    """Every label literal a role `.md` or spawn `.tmpl` file actually
    applies to a live PR (or issue) — via `gh ... --add-label <label>` or
    the `apply_label <n> <label>` helper in scripts/lib/gh-label.sh.

    D#2389: this used to match `gh api ... -f labels[]="<x>"`, the syntax
    the sandbox now blocks from a worktree (`gh api -X POST/PATCH/PUT/DELETE`
    is hard-blocked; see CLAUDE.md). The cards moved to `--add-label` /
    `apply_label` and this extractor was never updated, so it matched
    nothing — the exact vacuous-pass shape AC 7's non-empty assertion exists
    to catch.

    Requires whitespace directly after `--add-label`/`apply_label`, so a
    prose mention like `` `gh pr edit --add-label` `` (label-less, backtick
    immediately after the flag) is not mistaken for a real call site — same
    discipline as test_comment_line_is_not_a_call_site for Rule 2.
    """
    found: set[str] = set()
    # "a bare --add-label on an already-present label" is prose, not a label.
    found |= set(re.findall(r'--add-label\s+"?(?!on\s)([a-zA-Z0-9_-]+)"?', text))
    found |= set(re.findall(r'apply_label\s+\S+\s+"?([a-zA-Z0-9_-]+)"?', text))
    # Reviewers apply their pass labels through refresh-gate-label.sh <pr> <label> <sha>.
    found |= set(re.findall(
        r'refresh-gate-label\.sh"?\s+(?:\{pr_number\}|\$\{?\w+\}?|\d+)\s+"?([a-zA-Z0-9_-]+)', text
    ))
    return found


def _extract_created_labels(bootstrap_script_text: str) -> set[str]:
    """Rule 5: match `create_label "<label>"` call sites at line start —
    same shape as `_extract_has_label_call_sites` above. Anchoring on line
    start (not just `create_label\\s+"..."` anywhere) keeps this immune to
    the same comment-line trap Rule 2 exists to avoid, since the script's
    own header comment block lists label names in prose above the calls."""
    return set(
        re.findall(r'^create_label\s+"([a-zA-Z0-9_-]+)"', bootstrap_script_text, re.MULTILINE)
    )


def _known_label_union(
    loop_script_text: str, sweep_script_text: str, nack_source_text: str
) -> set[str]:
    """Union of the loop's _has_label call-site labels, the shared NACK array,
    and the sweep script's _KNOWN_LABELS — the full vocabulary something
    downstream actually reads.

    The NACK text is a separate argument since D#2455: the array lives in
    scripts/lib/merge-gate-labels.sh now, and the negative fixture below
    supplies its own.
    """
    return (
        _extract_has_label_call_sites(loop_script_text)
        | _extract_nack_labels(nack_source_text)
        | _extract_known_labels(sweep_script_text)
    )


def _all_applied_labels() -> set[str]:
    applied: set[str] = set()
    for path in sorted(AGENTS_DIR.glob("*.md")):
        applied |= _extract_applied_labels(path.read_text())
    for path in sorted(SPAWN_TEMPLATES_DIR.glob("*.tmpl")):
        applied |= _extract_applied_labels(path.read_text())
    return applied


# ---------------------------------------------------------------------------
# Rule 1 — CLAUDE.md extraction count (AC 3)
# ---------------------------------------------------------------------------


def test_extraction_count():
    labels = set(_extract_merge_gate_bullets(CLAUDE_MD.read_text()))
    assert labels == EXPECTED_MERGE_GATE_BULLETS, (
        f"CLAUDE.md's Merge Gate Protocol bullet list changed: extracted "
        f"{labels}, expected {EXPECTED_MERGE_GATE_BULLETS}"
    )


def test_extraction_count_fixture_with_two_entries_fails():
    """Non-vacuity proof for Rule 1: a fence holding a different set of
    entries must make the set-equality check fail, so the comparison against
    EXPECTED_MERGE_GATE_BULLETS is a real assertion and not decoration a
    reviewer would need to take on faith."""
    fixture = (
        "## Merge Gate Protocol\n\n"
        "**Default (loop auto-merge):** The loop's merging phase checks these labels:\n"
        "- `code-review-passed` — required, unconditionally\n"
        "- `security-review-passed` — conditional\n\n"
        "This is enforced elsewhere.\n"
    )
    labels = set(_extract_merge_gate_bullets(fixture))
    assert labels == {"code-review-passed", "security-review-passed"}
    with pytest.raises(AssertionError):
        assert labels == EXPECTED_MERGE_GATE_BULLETS, (
            "fixture fence deliberately holds a different set of bullets"
        )


# ---------------------------------------------------------------------------
# Rule 2 — call-site extraction, set equality against the real script (AC 4)
# ---------------------------------------------------------------------------


def test_call_site_labels_match_real_script():
    labels = _extract_has_label_call_sites(LOOP_SCRIPT.read_text())
    assert labels == EXPECTED_CALL_SITE_LABELS


# ---------------------------------------------------------------------------
# AC 5 — the trap, as an executed test case: a comment-only occurrence of a
# label string must not be extracted as a call site.
# ---------------------------------------------------------------------------


def test_comment_line_is_not_a_call_site():
    fixture_script = (
        '# provenance:external must treat security-passed as a hard merge-gate\n'
        '_has_label() { :; }\n'
        'if _has_label "$PR_NUM" "code-review-passed"; then\n'
        '  echo yes\n'
        'fi\n'
    )
    extracted = _extract_has_label_call_sites(fixture_script)
    assert "security-passed" not in extracted
    assert extracted == {"code-review-passed"}


# ---------------------------------------------------------------------------
# Rule 3 — reverse direction: every real call-site label is named in
# CLAUDE.md or on the reasoned allowlist (AC 6)
# ---------------------------------------------------------------------------


def test_call_site_labels_are_named_or_allowlisted():
    claude_labels = set(_extract_merge_gate_bullets(CLAUDE_MD.read_text()))
    call_sites = _extract_has_label_call_sites(LOOP_SCRIPT.read_text())
    unnamed = call_sites - claude_labels - set(CALL_SITE_ALLOWLIST)
    assert not unnamed, (
        f"call-site label(s) {unnamed} are neither named in CLAUDE.md's Merge "
        f"Gate Protocol list nor on CALL_SITE_ALLOWLIST with a stated reason"
    )


def test_call_site_allowlist_fixture_fails_on_new_label():
    """Non-vacuity proof for Rule 3: a fixture adding a fifth _has_label
    label, with CLAUDE.md's list and the allowlist untouched, must fail."""
    claude_labels = {"code-review-passed", "security-review-passed", "acceptance-passed"}
    fixture_script = (
        '_has_label "$PR_NUM" "code-review-passed"\n'
        '_has_label "$PR_NUM" "some-new-gate-label"\n'
    )
    call_sites = _extract_has_label_call_sites(fixture_script)
    unnamed = call_sites - claude_labels - set(CALL_SITE_ALLOWLIST)
    assert unnamed == {"some-new-gate-label"}


# ---------------------------------------------------------------------------
# Rule 4 — source-side assertion: every labels[]="<x>" literal applied by a
# role .md or spawn .tmpl is a label something downstream reads (AC 7, 8)
# ---------------------------------------------------------------------------


def test_applied_labels_extraction_nonempty_and_exact_count():
    """The extracted labels[] set is asserted non-empty AND equal to a
    checked-in expected SET before any membership check runs (AC 7) — an
    empty extraction would make the membership check below vacuously pass.
    Comparing against a set rather than a count means a failure here names
    the literal that was added or removed, not just a number that moved."""
    applied = _all_applied_labels()
    assert len(applied) > 0
    assert applied == EXPECTED_APPLIED_LABELS, (
        f"applied label literals across .claude/agents/*.md and "
        f"fx_engine/spawn_templates/*.tmpl changed: extracted {sorted(applied)}, "
        f"expected {sorted(EXPECTED_APPLIED_LABELS)}"
    )


def test_applied_labels_are_all_known():
    applied = _all_applied_labels()
    known = _known_label_union(
        LOOP_SCRIPT.read_text(), SWEEP_SCRIPT.read_text(), NACK_LABELS_LIB.read_text()
    )
    unknown = applied - known - set(APPLIED_LABEL_ALLOWLIST)
    assert not unknown, (
        f"applied label literal(s) {unknown} are applied by a role .md or "
        f"spawn .tmpl but are not read by the loop gate, its NACK list, the "
        f"sweep script's known-label list, or APPLIED_LABEL_ALLOWLIST with a "
        f"stated reason — this is the D#1958 defect shape"
    )


def test_needs_boss_allowlist_has_stated_reason():
    """AC 7 (D#2015): needs-boss is present in the applier set and is
    explicitly allowlisted with a stated reason, not just tolerated because
    it happens to already be in the sweep script's known-label list."""
    assert "needs-boss" in _all_applied_labels()
    assert APPLIED_LABEL_ALLOWLIST.get("needs-boss") == (
        "applied to an Issue, not a PR — never read by the merge gate"
    )


def test_unknown_applied_label_fixture_fails():
    """Non-vacuity proof for Rule 4 (AC 8): a fixture .md whose body applies
    --add-label "security-passed" must fail — this is the case that would
    have caught security-reviewer.md:84 at the source.

    Deliberately built from fixture loop/sweep text rather than the real
    files: the real sweep script's _KNOWN_LABELS keeps `security-passed` on
    the list forever (AC 19 — the GitHub label itself is never deleted, only
    the code paths that apply it), so a check against the live union alone
    would never flag this literal again after D#1958 lands. This fixture
    isolates the mechanism — extraction + set-difference — from that
    permanent historical entry, and proves the mechanism itself still fails
    correctly on an out-of-vocabulary label.
    """
    fixture_md = 'gh pr edit 1 --repo owner/repo --add-label "security-passed"\n'
    fixture_loop = (
        '_has_label "$PR_NUM" "code-review-passed"\n'
        '_NACK_LABELS=(\n'
        '  "acceptance-failed"\n'
        ')\n'
    )
    fixture_sweep = (
        '_KNOWN_LABELS=(\n'
        '  "code-review-passed"\n'
        '  "acceptance-passed"\n'
        '  "acceptance-failed"\n'
        ')\n'
    )
    applied = _extract_applied_labels(fixture_md)
    known = _known_label_union(fixture_loop, fixture_sweep, fixture_loop)
    unknown = applied - known
    assert unknown == {"security-passed"}


@pytest.mark.parametrize("card", [
    'bash scripts/refresh-gate-label.sh {pr_number} security-passed <reviewed_head_sha>',
    'bash "$OP_ROOT/scripts/refresh-gate-label.sh" 12 security-passed "$SHA"',
    'gh pr edit 1 \\\n     --add-label "security-passed"',
    'source scripts/lib/gh-label.sh && apply_label {pr_number} security-passed',
])
def test_every_way_a_card_applies_a_label_is_seen(card):
    prose = "A bare --add-label on an already-present label is a no-op; refresh-gate-label.sh refuses it.\n"
    assert _extract_applied_labels(prose + card) == {"security-passed"}


def test_an_unknown_label_in_a_real_card_fails(tmp_path, monkeypatch):
    card = tmp_path / "code-reviewer.md"
    real = (AGENTS_DIR / "code-reviewer.md").read_text()
    card.write_text(real.replace("{pr_number} code-review-passed", "{pr_number} code-review-ok"))
    monkeypatch.setitem(globals(), "AGENTS_DIR", tmp_path)
    with pytest.raises(AssertionError, match="code-review-ok"):
        test_applied_labels_are_all_known()


# ---------------------------------------------------------------------------
# Rule 5 — D#1910: every gate label the loop reads is created by bootstrap
# ---------------------------------------------------------------------------


def test_gate_labels_are_all_created_by_bootstrap():
    call_site_labels = _extract_has_label_call_sites(LOOP_SCRIPT.read_text())
    created_labels = _extract_created_labels(BOOTSTRAP_SCRIPT.read_text())
    missing = call_site_labels - created_labels
    assert not missing, (
        f"label(s) {missing} are read by the loop's merge gate at a _has_label "
        f"call site but scripts/bootstrap-github-labels.sh never creates them — "
        f"a fresh adopter repo can never satisfy this gate. This is the D#1910 "
        f"defect shape: creation was never an input to the other four rules."
    )


def test_bootstrap_missing_label_fixture_fails():
    """Non-vacuity proof for Rule 5: a fixture bootstrap script that omits
    `security-review-passed` (the exact D#1910 defect — creating the old
    `security-passed` name instead) must make the comparison report it
    missing. This is what proves Rule 5 has a real, executed failure path
    rather than a comment claiming immunity."""
    call_site_labels = {
        "browser-test-passed",
        "code-review-passed",
        "debater-confirmed",
        "security-review-passed",
    }
    fixture_bootstrap = (
        'create_label "code-review-passed"    "0E8A16" "..."\n'
        'create_label "security-passed"       "0E8A16" "..."\n'
        'create_label "security-needs-fix"    "B60205" "..."\n'
        'create_label "browser-test-passed"   "0E8A16" "..."\n'
        'create_label "debater-confirmed"     "0E8A16" "..."\n'
    )
    created_labels = _extract_created_labels(fixture_bootstrap)
    missing = call_site_labels - created_labels
    assert missing == {"security-review-passed"}
