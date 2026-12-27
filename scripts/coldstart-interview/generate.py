#!/usr/bin/env python3
"""Deterministic generator: coldstart-interview answers.json -> config.json + CLAUDE.project.md

Pure function of its inputs. No network calls, no GH calls, no subprocess calls.
Re-running against the same answers.json + questions.json always produces
byte-identical output (Spec item 5).

Usage:
    python3 generate.py --answers <path/to/answers.json> --out <output-dir> \
        [--manifest <path/to/questions.json>]

Writes exactly two files into --out:
    config.json        -- dial defaults derived from the "autonomy" topic
    CLAUDE.project.md  -- a project-specific CLAUDE.md overlay (NOT the canonical file)

A config.json already there is merged, not replaced: only the keys the answers
speak to change, and every other key (the repositories, the tests block, the
rest of the gates) is kept. One that cannot be read stops the run. Applying
never loosens: a value already there stays when the question was left at its
default, and when the answer would turn a gate off, raise an autonomy level or
add roles, unless --allow-looser names its key. What was written is listed.

Autonomy dials are different: only a lower level is recorded, and with
--apply-dials it is also put in force (apply_dials.py). Raising one is done on
the dashboard.

Never writes to any engine-sync [include] path (scripts/*.sh, hooks/*.py,
.claude/agents/*.md) or to the canonical CLAUDE.md body -- see
test_generate.py::test_engine_boundary_guard.

One field is the exception to "abandoned interview -> manifest defaults"
(Spec item 10): identity.boss_github_username. Every other answer safely
falls back to a manifest default when missing; this one does not, because a
missing or invalid value would silently ship a forbidden-identifier gate
that protects nobody's login (D#2558). See _validate_boss_github_username.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import sys
import tempfile
from pathlib import Path

CORE_TOPIC_IDS = ("mode", "identity", "stack", "deploy", "autonomy", "mission")

# GitHub login grammar (D#2558 D2): starts and ends with an alphanumeric,
# single hyphens only in between, 1-39 characters total. Byte-for-byte the
# same pattern as scripts/lib/identity-resolve.sh's SELF_LOGIN_GRAMMAR_REGEX
# -- bash and Python can't share a regex object across the language
# boundary, so keep the two in sync by hand if this ever changes (see
# scripts/coldstart-interview/tests/test_generate.py::
# test_self_login_grammar_matches_identity_resolve_sh, which reads that
# file's value rather than re-typing it, so a drift is caught rather than
# silently accepted).
SELF_LOGIN_GRAMMAR = re.compile(r"^[A-Za-z0-9](-?[A-Za-z0-9]){0,38}$")


class ConfigGenerationError(RuntimeError):
    """Raised when the supplied answers cannot produce a valid config.json.

    Currently only for identity.boss_github_username (D#2558 AC12/AC13): a
    missing/empty or grammar-invalid login refuses generation entirely,
    unlike every other field, which falls back to a manifest default."""

# Static ceiling table mirroring fx_engine/control_plane.py's dial definitions.
# Hardcoded (not shelled out to control_plane.py) so generation stays a pure
# function of answers.json + questions.json alone -- no dependency on a
# mutable runtime config file.
DIAL_CEILINGS = {
    "agent.spawn": 5,
    "archive.move": 5,
    "cost.spend": 5,
    "deps.bump": 5,
    "docs.write": 5,
    "external.system": 2,
    "intent.generate": 5,
    "memory.write": 5,
    "merge.fast-path": 5,
    "merge.standard": 5,
    "methodology.change": 2,
    "sandbox.modify": 1,
    "tests.add": 5,
}

# Maps an "autonomy" topic question id -> a dial name in DIAL_CEILINGS.
# Only questions with an explicit mapping become config.json dial entries;
# everything else in the autonomy topic (e.g. yes/no gate questions) is
# rendered into CLAUDE.project.md as prose instead.
AUTONOMY_QUESTION_TO_DIAL = {
    "agent_spawn_level": "agent.spawn",
    "merge_fast_path_level": "merge.fast-path",
    "external_system_level": "external.system",
    "intent_generate_level": "intent.generate",
}

# What the engine does when a config says nothing: what an absent gate or dial
# level is compared with. Mirrors control_plane.py, like the ceilings above.
BUILTIN_DEFAULTS = {
    "gates.human_approval_before_merge": False,
    "gates.security_review": True,
    "dials.agent.spawn": 4,
    "dials.merge.fast-path": 2,
    "dials.external.system": 1,
    "dials.intent.generate": 1,
}

DEFAULT_MANIFEST = Path(__file__).parent / "questions.json"

# Sibling data table driving active_roles derivation (Spec item 2, D#1622 Batch
# C1 -- data, not hardcoded generator if/else branches). Edit roles-map.json to
# change role gating, not this file.
DEFAULT_ROLES_MAP = Path(__file__).parent / "roles-map.json"

# The honest empty sentinel used as the manifest default for every "mission"
# topic field (questions.json). Never a fabricated plausible-sounding
# mission -- see build_claude_overlay()'s no-fabrication gate.
MISSION_PLACEHOLDER = "(not captured)"


def _has_real_mission_content(value: object) -> bool:
    """True only when `value` is real operator-supplied content -- i.e. not
    None, not empty/whitespace, and not the manifest's placeholder sentinel.
    Used to gate the Mission / Decision Constitution sections so an
    unanswered or still-default mission topic never renders fabricated
    content (Spec item 6)."""
    if value is None:
        return False
    text = str(value).strip()
    if not text:
        return False
    if text.casefold() == MISSION_PLACEHOLDER.casefold():
        return False
    return True


def load_manifest(manifest_path: Path) -> dict:
    with open(manifest_path, "r", encoding="utf-8") as f:
        return json.load(f)


def load_roles_map(roles_map_path: Path) -> dict:
    with open(roles_map_path, "r", encoding="utf-8") as f:
        return json.load(f)


def load_answers(answers_path: Path) -> dict:
    with open(answers_path, "r", encoding="utf-8") as f:
        return json.load(f)


def resolve_answers(manifest: dict, answers: dict) -> dict:
    """Merge the manifest's per-question defaults with whatever the answers
    file actually supplied. Missing topics, missing questions, and a
    completely empty/partial answers file are all handled the same way:
    fall back to the manifest default. This is what makes the generator
    tolerant of an abandoned interview (Spec item 10).

    Returns: { topic_id: { question_id: value } } covering every topic and
    question declared in the manifest (core AND optional), so downstream
    code can look up any answer without KeyErrors.
    """
    resolved: dict = {}
    answer_topics = answers.get("topics", {}) if isinstance(answers, dict) else {}
    for topic in manifest.get("topics", []):
        topic_id = topic["id"]
        answered_topic = answer_topics.get(topic_id, {}) or {}
        resolved_topic = {}
        for q in topic.get("questions", []):
            qid = q["id"]
            if qid in answered_topic and answered_topic[qid] not in (None, ""):
                resolved_topic[qid] = answered_topic[qid]
            else:
                resolved_topic[qid] = q.get("default")
        resolved[topic_id] = resolved_topic
    return resolved


def build_config(resolved: dict) -> dict:
    """Build the config.json dial-defaults payload. Only the four autonomy
    questions with an explicit dial mapping become dial entries; dial keys
    are always a subset of DIAL_CEILINGS (which mirrors control_plane.py's
    dial names -- Spec item 6)."""
    autonomy = resolved.get("autonomy", {})
    dials = {}
    for qid, dial_name in AUTONOMY_QUESTION_TO_DIAL.items():
        if qid not in autonomy:
            continue
        level = autonomy[qid]
        try:
            level = int(level)
        except (TypeError, ValueError):
            continue
        ceiling = DIAL_CEILINGS.get(dial_name, 5)
        level = max(1, min(level, ceiling))
        dials[dial_name] = {"level": level, "ceiling": ceiling, "directives": []}

    identity = resolved.get("identity", {})
    stack = resolved.get("stack", {})
    deploy = resolved.get("deploy", {})
    mode = resolved.get("mode", {})

    return {
        "dials": dials,
        # Top-level, not nested under "project": fx_engine/schema_validator.py's
        # CONFIG_SCHEMA requires boss_github_username at the config root, and
        # scripts/lib/identity-resolve.sh and scripts/lib/trust_id_resolver.py
        # both read it from there (D#2558).
        "boss_github_username": identity.get("boss_github_username", "") or "",
        "project": {
            "name": identity.get("project_name"),
            "description": identity.get("project_description"),
            "repo_owner": identity.get("repo_owner"),
            "primary_domain": identity.get("primary_domain"),
            "primary_language": stack.get("primary_language"),
            "deploy_target": deploy.get("deploy_target"),
        },
        "project_mode": mode.get("project_kind", "existing"),
        "gates": {
            "human_approval_before_merge": str(autonomy.get("human_approval_before_merge", "no")).lower() == "yes",
            "security_review": str(autonomy.get("security_review_required", "yes")).lower() == "yes",
        },
    }


def _validate_boss_github_username(value: str) -> None:
    """D#2558 AC12/AC13: refuse to generate config.json when
    boss_github_username is missing, blank, or grammar-invalid. Every other
    answer in this generator degrades to a manifest default when unanswered
    (Spec item 10); this is the one deliberate exception, because a missing
    or invalid value would ship a forbidden-identifier gate that protects
    nobody's login rather than fail loudly at install."""
    stripped = (value or "").strip()
    if not stripped:
        raise ConfigGenerationError(
            "boss_github_username is missing or empty -- .autonomous-team/config.json "
            "will not be generated without it. Answer the identity topic's GitHub-login "
            "question in the coldstart interview (or set boss_github_username directly "
            "in answers.json) and re-run the generator."
        )
    if not SELF_LOGIN_GRAMMAR.match(stripped):
        raise ConfigGenerationError(
            f"boss_github_username {stripped!r} is not a valid GitHub login (letters, "
            "digits, and single internal hyphens only) -- .autonomous-team/config.json "
            "will not be generated with an invalid value. Fix the answer and re-run "
            "the generator."
        )


def build_active_roles(resolved: dict, roles_map: dict) -> list:
    """Derive the sorted active_roles allowlist from resolved answers and the
    roles-map.json data table (Spec items 1-4, 6). Always-on core roles are
    unconditional; UI-only roles gate on stack.has_frontend; release/runbook/
    incident roles gate on deploy.deploy_target being a real environment
    (not none/local/n/a/blank)."""
    stack = resolved.get("stack", {})
    deploy = resolved.get("deploy", {})

    roles = set(roles_map.get("always_on", []))

    if str(stack.get("has_frontend", "no")).strip().lower() == "yes":
        roles |= set(roles_map.get("frontend_gated", []))

    non_real_targets = {str(v).strip().lower() for v in roles_map.get("non_real_deploy_targets", [])}
    deploy_target = str(deploy.get("deploy_target", "")).strip().lower()
    if deploy_target not in non_real_targets:
        roles |= set(roles_map.get("deploy_gated", []))

    return sorted(roles)


def build_claude_overlay(resolved: dict) -> str:
    identity = resolved.get("identity", {})
    stack = resolved.get("stack", {})
    deploy = resolved.get("deploy", {})
    autonomy = resolved.get("autonomy", {})
    mission = resolved.get("mission", {})

    product_vision = mission.get("product_vision")
    why_now = mission.get("why_now")
    guiding_principles = mission.get("guiding_principles")

    lines = []
    lines.append(f"# {identity.get('project_name', 'Project')} — Project Overlay")
    lines.append("")
    lines.append(
        "This file is generated by `scripts/coldstart-interview/generate.py` from "
        "`answers.json`. It is a project-specific overlay, NOT part of the engine-synced "
        "canonical CLAUDE.md. Re-run the generator after editing `answers.json` to "
        "regenerate this file rather than hand-editing it."
    )
    lines.append("")
    lines.append(
        "**Pointer line** — add this line near the top of the canonical `CLAUDE.md` "
        "(this generator does not do so automatically; wiring is a Slice C follow-on):"
    )
    lines.append("")
    lines.append("> See `CLAUDE.project.md` for project-specific overlay and customization.")
    lines.append("")
    lines.append("## Project Identity")
    lines.append("")
    lines.append(f"- **Name:** {identity.get('project_name')}")
    lines.append(f"- **Description:** {identity.get('project_description')}")
    lines.append(f"- **Repo owner:** {identity.get('repo_owner')}")
    lines.append(f"- **Domain:** {identity.get('primary_domain')}")
    lines.append(f"- **Target users:** {identity.get('target_users')}")
    lines.append("")

    # No-fabrication gate (Spec items 5-6): only emit "## Mission" when the
    # operator supplied real product_vision or why_now content -- never a
    # placeholder-derived fake mission.
    if _has_real_mission_content(product_vision) or _has_real_mission_content(why_now):
        lines.append("## Mission")
        lines.append("")
        if _has_real_mission_content(product_vision):
            lines.append(str(product_vision))
            lines.append("")
        if _has_real_mission_content(why_now):
            lines.append(f"**Why now:** {why_now}")
            lines.append("")

    lines.append("## Tech Stack")
    lines.append("")
    lines.append(f"- **Primary language:** {stack.get('primary_language')}")
    lines.append(f"- **Framework/runtime:** {stack.get('runtime_framework')}")
    lines.append(f"- **Package manager:** {stack.get('package_manager')}")
    lines.append(f"- **Test framework:** {stack.get('test_framework')}")
    lines.append(f"- **Has frontend:** {stack.get('has_frontend')}")
    lines.append("")
    lines.append("## Deploy Target")
    lines.append("")
    lines.append(f"- **Deploy target:** {deploy.get('deploy_target')}")
    lines.append(f"- **CI provider:** {deploy.get('ci_provider')}")
    lines.append(f"- **Staging environment:** {deploy.get('has_staging_env')}")
    lines.append(f"- **Release cadence:** {deploy.get('release_cadence')}")
    if deploy.get("hosting_provider") not in (None, "n/a"):
        lines.append(f"- **Hosting provider:** {deploy.get('hosting_provider')}")
    if deploy.get("domain") not in (None, "n/a"):
        lines.append(f"- **Domain:** {deploy.get('domain')}")
    lines.append("")
    lines.append("## Autonomy Dials")
    lines.append("")
    lines.append(
        "A dial answer below the default (agent.spawn, merge.fast-path, "
        "external.system, intent.generate) is put in force and noted in "
        "`config.json`. A level is raised on the dashboard."
    )
    lines.append(f"- **Human approval required before merge:** {autonomy.get('human_approval_before_merge')}")
    lines.append(f"- **Security review required on every PR:** {autonomy.get('security_review_required')}")
    lines.append("")

    # No-fabrication gate (Spec items 5-6): only emit "## Decision
    # Constitution" when the operator supplied real guiding_principles.
    if _has_real_mission_content(guiding_principles):
        lines.append("## Decision Constitution")
        lines.append("")
        lines.append(str(guiding_principles))
        lines.append("")

    lines.append(
        "_Role-roster trimming is applied via config.json's `active_roles` "
        "field. Initial backlog seeding and provenance-marker coordination "
        "with the engine-sync three-way merge remain Slice C follow-ons and "
        "are not applied by this generator._"
    )
    lines.append("")
    return "\n".join(lines)


def read_existing_config(path: Path) -> dict:
    """The config.json already in the output folder, {} when there is none."""
    if not os.path.lexists(path):
        return {}
    problem = None
    if path.is_symlink() or not path.is_file():
        problem = "it is not a plain file"
    else:
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            problem = str(exc)
        else:
            if isinstance(data, dict):
                return data
            problem = "it does not hold one JSON object"
    raise ConfigGenerationError(
        f"cannot read {path}: {problem}. Nothing was written; fix or move that file and run this again."
    )


# Which questions stand behind a config key. All left at their default means the
# person gave no answer for it.
QUESTIONS_BEHIND = {
    "boss_github_username": [("identity", "boss_github_username")],
    "project_mode": [("mode", "project_kind")],
    "project.name": [("identity", "project_name")],
    "project.description": [("identity", "project_description")],
    "project.repo_owner": [("identity", "repo_owner")],
    "project.primary_domain": [("identity", "primary_domain")],
    "project.primary_language": [("stack", "primary_language")],
    "project.deploy_target": [("deploy", "deploy_target")],
    "gates.human_approval_before_merge": [("autonomy", "human_approval_before_merge")],
    "gates.security_review": [("autonomy", "security_review_required")],
    "active_roles": [("stack", "has_frontend"), ("deploy", "deploy_target")],
    **{f"dials.{dial}": [("autonomy", qid)] for qid, dial in AUTONOMY_QUESTION_TO_DIAL.items()},
}


# The manifest defaults that stand for "somebody's value goes here". Never applied.
PLACEHOLDERS = {
    "project.name": "my-project",
    "project.description": "A software project.",
    "project.repo_owner": "your-org",
    "project.primary_domain": "general software",
}


def unreached_keys(answers: dict) -> set:
    """Keys whose topics the interview never got to."""
    reached = set(answers.get("topics", {}))
    return {key for key, questions in QUESTIONS_BEHIND.items() if not any(t in reached for t, _ in questions)}


def unanswered_keys(manifest: dict, resolved: dict) -> set:
    defaults = {
        (topic["id"], q["id"]): str(q.get("default", ""))
        for topic in manifest.get("topics", [])
        for q in topic.get("questions", [])
    }
    return {
        key
        for key, questions in QUESTIONS_BEHIND.items()
        if all(str(resolved.get(t, {}).get(q, "")) == defaults.get((t, q), "") for t, q in questions)
    }


# What names the project and its accounts; nothing here is a setting.
_IDENTITY_KEYS = frozenset({"_comment", "repo", "code_repo", "code_branch_prefix", "code_default_branch",
                            "pr_plane_default", "bot_account", "bot_account_id", "boss_github_username"})


def _looser(key: str, old: object, new: object) -> bool:
    """True when `new` allows more than `old` does."""
    if key.startswith("gates."):
        return new is False and old is not False
    if key == "active_roles":
        return not isinstance(old, list) or bool(set(new) - set(old))
    return False


def merge_config(existing: dict, new: dict, unanswered: set = frozenset(), allow: set = frozenset(),
                 unreached: set = frozenset()):
    """`existing` with the values the answers speak to taken from `new`.

    A value already there stays when the person gave no answer, and when the
    answer would loosen it and its key is not in `allow`. Returns
    (merged, written, kept): written is [(key, value)], kept [(key, old, new)].
    """
    merged = dict(existing)
    written, kept = [], []

    def settle(key, have, old, value) -> bool:
        if have and old == value:
            return False
        if PLACEHOLDERS.get(key) == value or (existing and key in unreached):
            return False
        if have and key in unanswered and key not in allow:
            return False
        if have and key not in allow and _looser(key, old, value):
            kept.append((key, old, value))
            return False
        written.append((key, value))
        return True

    # A config holding more than the repo and account keys. Only one without
    # anything else just takes the answers.
    in_use = bool(set(existing) - _IDENTITY_KEYS)

    def loosens_the_default(key, value) -> bool:
        """For a gate the file does not name: true when the answer must not be
        written, because it allows more than the built-in default."""
        default = BUILTIN_DEFAULTS.get(key)
        if not in_use or default is None or key in allow or not _looser(key, default, value):
            return False
        if key not in unanswered and key not in unreached:
            kept.append((key, default, value))
        return True

    for key, value in new.items():
        old = existing.get(key)
        if key in ("project", "gates"):
            section = dict(old) if isinstance(old, dict) else {}
            for name, item in value.items():
                if name not in section and loosens_the_default(f"{key}.{name}", item):
                    continue
                if settle(f"{key}.{name}", name in section, section.get(name), item):
                    section[name] = item
            merged[key] = section
        elif key == "dials":
            # Only a lowered level is recorded: a higher one is not applied
            # (apply_dials.py), and the file must not look as if it were.
            dials = dict(old) if isinstance(old, dict) else {}
            for name, dial in value.items():
                dotted, have = f"dials.{name}", dials.get(name)
                if not isinstance(have, dict):
                    if dial["level"] < BUILTIN_DEFAULTS[dotted]:
                        dials[name] = dial
                        written.append((dotted, dial["level"]))
                    continue
                now = have.get("level")
                # An entry without a usable level stands for the built-in one.
                if dial["level"] >= (now if isinstance(now, int) else BUILTIN_DEFAULTS[dotted]):
                    continue
                dials[name] = {**dial, **have, "level": dial["level"]}
                written.append((dotted, dial["level"]))
            if dials:
                merged[key] = dials
        elif settle(key, key in existing and old not in (None, ""), old, value):
            merged[key] = value
    return merged, written, kept


def write_atomically(path: Path, text: str) -> None:
    mode = path.stat().st_mode & 0o777 if path.is_file() else 0o644
    handle, temporary = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        if os.path.lexists(temporary):
            os.unlink(temporary)


def generate(
    answers_path: Path,
    out_dir: Path,
    manifest_path: Path = DEFAULT_MANIFEST,
    roles_map_path: Path = DEFAULT_ROLES_MAP,
    allow_looser: set = frozenset(),
    in_force=None,
):
    """Returns (written, kept) as merge_config does."""
    manifest = load_manifest(manifest_path)
    answers = load_answers(answers_path)
    resolved = resolve_answers(manifest, answers)
    roles_map = load_roles_map(roles_map_path)

    config_path = out_dir / "config.json"
    overlay_path = out_dir / "CLAUDE.project.md"
    existing = read_existing_config(config_path)

    config = build_config(resolved)
    # A login set in the file by hand counts when the interview has none.
    if not config["boss_github_username"] and existing.get("boss_github_username"):
        config["boss_github_username"] = existing["boss_github_username"]
    # Fail closed before anything is written -- D#2558 AC12: a half-written
    # output dir on a rejected login would be worse than no output at all.
    _validate_boss_github_username(config["boss_github_username"])
    config["active_roles"] = build_active_roles(resolved, roles_map)
    if in_force is not None:
        # The interview does not raise a level, so one above the level in use is not written.
        limits = in_force(config["dials"])
        config["dials"] = {name: dial for name, dial in config["dials"].items()
                           if dial["level"] <= limits.get(name, dial["level"])}
    merged, written, kept = merge_config(existing, config, unanswered_keys(manifest, resolved), allow_looser,
                                         unreached_keys(answers))
    # The overlay states what is in force, not an answer that was not applied.
    for question, gate in (("human_approval_before_merge", "human_approval_before_merge"),
                           ("security_review_required", "security_review")):
        resolved.setdefault("autonomy", {})[question] = "no" if merged["gates"].get(gate) is False else "yes"
    for key, placeholder in PLACEHOLDERS.items():
        section, name = key.split(".")
        question = QUESTIONS_BEHIND[key][0][1]
        if resolved.get("identity", {}).get(question) == placeholder:
            resolved["identity"][question] = merged.get(section, {}).get(name) or "(not set)"
    overlay = build_claude_overlay(resolved)

    out_dir.mkdir(parents=True, exist_ok=True)
    write_atomically(config_path, json.dumps(merged, indent=2, sort_keys=True) + "\n")
    write_atomically(overlay_path, overlay)
    return written, kept


def report(written: list, kept: list, args) -> None:
    config = args.out / "config.json"
    if written:
        print(f"Written to {config}:")
        for key, value in written:
            print(f"  {key} = {json.dumps(value)}")
    else:
        print(f"Nothing in {config} needed changing.")
    if not kept:
        return
    print("Kept as they were, because the answer would allow more:")
    print("Each command below switches a protection off and needs the person's own yes.")
    again = [sys.executable or "python3", "-I", os.path.abspath(__file__),
             "--answers", os.path.abspath(args.answers), "--out", os.path.abspath(args.out)]
    for key, old, new in kept:
        print(f"  {key} stays {json.dumps(old)} (your answer: {json.dumps(new)}). To change it:")
        print(f"    {shlex.join([*again, '--allow-looser', key])}")


def apply_dial_answers(args) -> None:
    sys.path.insert(0, str(Path(__file__).resolve().parent))  # -I leaves it out
    import apply_dials

    resolved = resolve_answers(load_manifest(args.manifest), load_answers(args.answers))
    dials = {name: dial["level"] for name, dial in build_config(resolved)["dials"].items()}
    apply_dials.apply(dials, list(AUTONOMY_QUESTION_TO_DIAL.values()))


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--answers", required=True, type=Path, help="Path to answers.json")
    parser.add_argument("--out", required=True, type=Path, help="Output directory")
    parser.add_argument(
        "--manifest",
        type=Path,
        default=DEFAULT_MANIFEST,
        help="Path to questions.json (defaults to the manifest next to this script)",
    )
    parser.add_argument(
        "--roles-map",
        type=Path,
        default=DEFAULT_ROLES_MAP,
        help="Path to roles-map.json (defaults to the map next to this script)",
    )
    parser.add_argument(
        "--allow-looser",
        action="append",
        default=[],
        choices=sorted(key for key in QUESTIONS_BEHIND if not key.startswith("dials.")),
        metavar="KEY",
        help="Apply the answer for this key although it allows more than the value in config.json",
    )
    parser.add_argument(
        "--apply-dials",
        action="store_true",
        help="Put lower dial answers in force for this project (the interview passes this)",
    )
    args = parser.parse_args(argv)

    try:
        limits = None
        if args.apply_dials:
            sys.path.insert(0, str(Path(__file__).resolve().parent))  # -I leaves it out
            import apply_dials

            limits = apply_dials.in_force
        written, kept = generate(args.answers, args.out, args.manifest, args.roles_map, set(args.allow_looser),
                                 limits)
        report(written, kept, args)
        if args.apply_dials:
            apply_dial_answers(args)
    except ConfigGenerationError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
