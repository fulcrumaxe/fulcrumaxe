"""fx_engine/pr_execution_policy.py — decide whether a reviewer or acceptance-
tester spawned for a PR may run PR-head code (pytest, scripts/ci/run-guards.sh,
suite scripts) on the operator host, or must stick to static review plus CI.

D#2644: the code plane is public and takes outside contributions. Every
reviewer and acceptance-tester today runs PR-head code with the operator's
full environment and ambient `gh` login. This module is the one resolver both
the rendered spawn prompt (via ``HOST_EXECUTION: host|static-only``, see
``apply_host_execution`` below) and the role cards key off, so a reviewer and
its own prompt never disagree about which case they are in.

Fails closed by construction: ``resolve()`` returns ``"host"`` only when the
PR-author check (``pr_intake_gate.py``) confirms the PR's author is internal
AND — whenever a ``discussion`` is given — the Discussion-provenance check
(``external_intake_gate.py``) also confirms internal. With no ``discussion``
argument, the PR-author check alone decides: this matches the Spec's own
acceptance table (row 2) and is not a gap. Any other outcome, including a
non-1 exit from either CLI, a timeout, a missing script, or any other
exception, is ``"static-only"``. PR text can never change the mode: it is
decided from subprocess exit codes, never from anything the PR itself says.

This module does not itself read any environment variable, and no PR- or
Discussion-supplied text reaches either check. But the two CLIs it shells out
to are ordinary subprocesses and inherit the operator's full environment —
``_run_cli()`` passes no ``env=`` — and both consult operator-controlled
variables of their own: ``external_intake_gate.py``'s trust set always
includes whichever login ``AUTONOMOUS_TEAM_BOT_ACCOUNT`` names, and
``AUTONOMOUS_TEAM_REPO`` / ``AUTONOMOUS_TEAM_STATE_DIR`` can repoint which
repo's collaborators and which cache the CLIs read. None of that is
contributor-controlled — a PR author cannot set the operator host's
environment — but it means "no environment variable can change the outcome"
is false read as a claim about the process tree as a whole, and is corrected
here rather than repeated.

Both CLIs already exist and are already what the merge gates call, so this
adds no new provenance logic:

  - ``scripts/lib/pr_intake_gate.py security-required-pr <pr> --repo <slug>``
    exits 1 only when the PR's author is confirmed in the trust set (an
    internal PR). 0 means external/security-required, 3 means unreadable.
  - ``scripts/lib/external_intake_gate.py security-required <discussion>``
    exits 1 only when the Discussion's ``provenance:external`` label is
    confirmed absent. 0/3/4 all mean required or unknown.

Neither of those two files is touched by this change (they differ across the
two planes); this module calls their CLIs by subprocess so it stays
byte-identical on both.
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path
from typing import Optional

# The two modes this module ever returns. Anything that isn't exactly HOST is
# treated as STATIC_ONLY — see normalize_mode().
HOST = "host"
STATIC_ONLY = "static-only"

# Bounded so a hung `gh` call behind either CLI can't hang a reviewer spawn.
_TIMEOUT_SECONDS = 60

# Literal markers a template wraps around a step that runs PR-head code.
# apply_host_execution() leaves the wrapped content untouched under "host"
# (only the marker lines themselves are added to the render) and replaces the
# whole wrapped span, markers included, under "static-only".
HOST_EXEC_BEGIN = "<!-- HOST_EXEC_BEGIN -->"
HOST_EXEC_END = "<!-- HOST_EXEC_END -->"

# Literal sentinel a template places wherever the rendered HOST_EXECUTION
# line belongs. Not a `{{var}}` token — it is replaced by this module, after
# spawn_templates.render_body() has already finished its own substitution,
# so no change is needed to spawn_templates.py's variable contract.
_HOST_EXECUTION_LINE_SENTINEL = "HOST_EXECUTION: __PR_HOST_EXECUTION_MODE__"

# Literal sentinel a template places wherever an absolute path to the
# operator checkout belongs. Not a `{{var}}` token — replaced here for the
# same reason _HOST_EXECUTION_LINE_SENTINEL is: this runs after
# spawn_templates.render_body() has already finished its own substitution.
#
# D#2644 fix-round 2 (security round 2, blocking): a step that anchors an
# import or a script invocation to "the operator checkout" must never
# resolve that path from git plumbing at review time.
# `git rev-parse --git-common-dir` only finds the operator checkout when cwd
# is a LINKED worktree of it. scripts/lib/verify-tree.sh's
# verify_tree_build deliberately builds a standalone tree instead
# (`git clone --shared` — its own `.git`, a borrowed object store via
# objects/info/alternates), so from inside a verify-tree that idiom resolves
# to the PR-head tree itself, not the operator root — exactly backwards
# under static-only mode, whose entire point is to never touch PR-head code.
# Render the value once, absolutely, at spawn time instead, reusing
# _repo_root() below rather than adding a second resolver.
_OPERATOR_ROOT_SENTINEL = "__PR_OPERATOR_ROOT__"


def _repo_root() -> Path:
    """The operator checkout this module itself lives in — never the PR head."""
    return Path(__file__).resolve().parent.parent


def _run_cli(cmd: list[str], *, run) -> tuple[Optional[int], str]:
    """Run *cmd*, returning (exit_code, "") on any completed run, or
    (None, detail) for a timeout or any other exception. Never raises.
    """
    try:
        proc = run(cmd, capture_output=True, text=True, timeout=_TIMEOUT_SECONDS)
    except subprocess.TimeoutExpired:
        return None, f"timeout after {_TIMEOUT_SECONDS}s: {' '.join(cmd)}"
    except Exception as exc:  # noqa: BLE001 — fail closed on anything, not just the two named cases
        return None, f"{exc.__class__.__name__}: {exc}"
    return proc.returncode, ""


def resolve(
    pr: int,
    pr_repo: str,
    discussion: Optional[int] = None,
    *,
    run=subprocess.run,
) -> tuple[str, str]:
    """Decide ``"host"`` vs ``"static-only"`` for a reviewer spawned against *pr*.

    Both checks are required for ``"host"`` when *discussion* is given; with
    no *discussion*, the PR-author check alone decides (see module docstring).

    Returns ``(mode, reason)``. *reason* is a short human-readable string
    naming which check produced the result — always non-empty when the mode
    is ``static-only``.

    *run* is the subprocess runner, injectable for tests (defaults to
    ``subprocess.run``) so the table in
    ``fx_engine/tests/test_pr_execution_policy.py`` can exercise every branch
    without a real ``gh`` login.
    """
    root = _repo_root()
    pr_intake_gate = root / "scripts" / "lib" / "pr_intake_gate.py"
    pr_code, pr_detail = _run_cli(
        [sys.executable, str(pr_intake_gate), "security-required-pr", str(pr), "--repo", pr_repo],
        run=run,
    )
    if pr_code is None:
        return STATIC_ONLY, f"pr_intake_gate.py did not complete ({pr_detail})"
    if pr_code != 1:
        return STATIC_ONLY, f"pr_intake_gate.py security-required-pr exited {pr_code} (not confirmed internal)"

    if discussion is None:
        return HOST, "pr_intake_gate.py confirmed an internal PR author; no Discussion to cross-check"

    external_intake_gate = root / "scripts" / "lib" / "external_intake_gate.py"
    disc_code, disc_detail = _run_cli(
        [sys.executable, str(external_intake_gate), "security-required", str(discussion)],
        run=run,
    )
    if disc_code is None:
        return STATIC_ONLY, f"external_intake_gate.py did not complete ({disc_detail})"
    if disc_code != 1:
        return STATIC_ONLY, f"external_intake_gate.py security-required exited {disc_code} (not confirmed internal)"

    return HOST, "pr_intake_gate.py and external_intake_gate.py both confirmed internal"


def normalize_mode(mode: str) -> str:
    """Fail-closed normalization: only the exact literal ``"host"`` is host.

    A missing, empty, or unrecognized mode (a stale caller, a typo, a value
    that leaked in from somewhere other than ``resolve()``) renders as
    ``static-only`` rather than raising or defaulting to the more permissive
    option.
    """
    return HOST if mode == HOST else STATIC_ONLY


def host_execution_line(mode: str) -> str:
    """Render the ``HOST_EXECUTION: <mode>`` line for a spawn prompt."""
    return f"HOST_EXECUTION: {normalize_mode(mode)}"


# Zero-width space: invisible to a human or an agent reading the rendered
# prompt, but it breaks an exact-string match against the sentinel/marker
# literals above.
_ZWSP = "​"


def neutralize_host_execution_text(text: str) -> str:
    """Break any literal ``HOST_EXECUTION:`` / ``HOST_EXEC_BEGIN`` / ``HOST_EXEC_END``
    control string inside *text* so it cannot be mistaken for a real mode line
    or span marker once concatenated into a rendered spawn prompt.

    D#2644 fix-round (should-fix item 4): ``apply_host_execution()`` above
    only ever processes the rendered *template* body. The task prompt is
    substituted into that same body too (as the template's ``{{task_brief}}``
    slot, ahead of the sentinel and every span in the three PR-scoped
    templates) and is then appended a SECOND time, verbatim and unprocessed,
    by ``prompt_builder.py``'s own TASK_PROMPT section. A task prompt built
    from PR- or Discussion-derived text (a title, a body, a comment) could
    otherwise contain these exact literal strings: as ``{{task_brief}}`` input
    an injected ``<!-- HOST_EXEC_BEGIN -->`` with no matching END swallows
    everything up to the template's own real END marker, and an injected
    ``HOST_EXECUTION: host`` line sits in the assembled prompt next to the
    real, resolved line, contradicting it. Call this once on the task prompt,
    before it is used either way — the substitution below is inert for the
    overwhelming majority of task prompts, which never contain any of these
    strings.
    """
    if not text:
        return text
    text = text.replace(HOST_EXEC_BEGIN, f"<!-- HOST_EXEC{_ZWSP}_BEGIN -->")
    text = text.replace(HOST_EXEC_END, f"<!-- HOST_EXEC{_ZWSP}_END -->")
    text = text.replace("HOST_EXECUTION:", f"HOST_EXECUTION{_ZWSP}:")
    return text


def _static_only_section(pr: int, pr_repo: str) -> str:
    return (
        "Static review only under HOST_EXECUTION: static-only. Do not run any code from "
        "the PR head on this host: no test runner, no suite script, no linter invocation "
        "against the PR's own files. Review the diff statically and read CI instead:\n"
        f"  gh pr checks {pr} --repo {pr_repo}\n"
        'Report `tests_run: []` with `skip_reason: "host_execution_static_only"`.'
    )


def apply_host_execution(body: str, mode: str, *, pr: Optional[int] = None, pr_repo: str = "") -> str:
    """Post-process a rendered template *body* for the resolved *mode*.

    Three independent, literal substitutions — none is a ``{{var}}`` token,
    so this runs after ``spawn_templates.render_body()`` has already done its
    own substitution and needs no change to that module's variable contract:

    1. The ``HOST_EXECUTION: __PR_HOST_EXECUTION_MODE__`` sentinel line, if
       present, becomes ``HOST_EXECUTION: <normalized mode>``.
    2. Every ``__PR_OPERATOR_ROOT__`` sentinel, if present, becomes the
       absolute path from ``_repo_root()`` — the operator checkout this
       process itself is running from. Applied unconditionally (regardless
       of *mode*): a step anchoring to the operator checkout needs the real
       path whether it runs under host or static-only, and the value must
       never depend on the reviewing agent's cwd (see the sentinel's own
       docstring above for why a git-plumbing guess fails inside a
       ``verify_tree_build`` tree).
    3. Every ``<!-- HOST_EXEC_BEGIN -->...<!-- HOST_EXEC_END -->`` wrapped
       span. Under ``"host"`` the span is left exactly as written (including
       its marker lines). Under anything else — the fail-closed default —
       the whole span, markers included, is replaced with a short
       static-review instruction naming *pr* / *pr_repo*.

    A *body* with none of the sentinel/marker forms (most roles) is returned
    unchanged.
    """
    from fx_engine import project_paths

    resolved = normalize_mode(mode)
    body = body.replace(_HOST_EXECUTION_LINE_SENTINEL,
                        project_paths.engine_refs(host_execution_line(resolved)))
    # The project, not the engine folder: the names behind it are written for the
    # project's layout (.fulcrumaxe/engine/scripts/... in layout 2).
    body = body.replace(_OPERATOR_ROOT_SENTINEL, str(project_paths.install_root()))

    if resolved == HOST:
        return body

    out: list[str] = []
    i = 0
    while True:
        start = body.find(HOST_EXEC_BEGIN, i)
        if start == -1:
            out.append(body[i:])
            break
        out.append(body[i:start])
        end = body.find(HOST_EXEC_END, start)
        if end == -1:
            # Unterminated marker — leave the rest untouched rather than
            # silently dropping content a template author didn't intend to lose.
            out.append(body[start:])
            break
        end += len(HOST_EXEC_END)
        out.append(project_paths.engine_refs(_static_only_section(pr or 0, pr_repo)))
        i = end
    return "".join(out)
