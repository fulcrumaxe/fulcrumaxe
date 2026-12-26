#!/usr/bin/env python3
"""Does every path a spawn prompt names exist in a fresh two-repository install?

    python3 tests/two_repo_prompt_paths.py <installed-project>

A template in the engine's source names engine files where layout 1 has them; the
installed engine rewrites them when it renders the prompt. So the check reads the
rendered prompt of every role, from the installed engine, never the source text.
The installed agent cards are checked by tests/installed_text_paths.py.
Run from tests/test_coldstart_two_repo_layout2.sh.
"""
from __future__ import annotations

import os
import sys

from installed_text_paths import FILE_SUFFIXES, MODULE, PATH

# The roles a normal day spawns: nothing they are told to run may be missing.
DAILY = ("technical-architect", "security-expert", "cost-analyst", "product-owner",
         "performance-expert", "project-manager", "executor", "code-reviewer",
         "security-reviewer", "browser-tester", "acceptance-tester")
# Names that are meant not to exist: made-up examples, and scripts a prompt
# names only to say they must never be run.
NOT_FILES = {"fx_engine/foo.py", "scripts/bar.sh", "scripts/loop-trigger.sh",
             "scripts/run-loop-iteration.sh", "fx_engine/_start_loop_run.py"}


def absent(project: str, text: str) -> tuple[list[str], int]:
    out, checked = [], 0
    for match in PATH.finditer(text):
        after = text[match.end():match.end() + 2]
        if after[:1] in ("<", "{", "$") or (
                after[:1] == "*" and (after != "**" or match.group(1)[-1] in "/-_")):
            continue
        path = match.group(1).rstrip(".-/")
        checked += 1
        full = os.path.join(project, path)
        stem, suffix = os.path.splitext(full)
        function = suffix and suffix not in FILE_SUFFIXES and os.path.isfile(stem + ".py")
        name = path.removeprefix(".fulcrumaxe/engine/")
        if not os.path.exists(full) and not function and name not in NOT_FILES:
            out.append(path)
    for match in MODULE.finditer(text):
        checked += 1
        full = os.path.join(project, *match.group(1).split("."))
        if not os.path.isfile(full + ".py") and not os.path.isdir(full):
            out.append("-m " + match.group(1))
    return out, checked


def main(argv: list[str]) -> int:
    project = os.path.realpath(argv[0])
    engine = os.path.join(project, ".fulcrumaxe", "engine")
    for name in [n for n in os.environ if n.startswith(("FX_", "AUTONOMOUS_TEAM_"))
                 or n in ("REPO_ROOT", "CLAUDE_PROJECT_DIR")]:
        del os.environ[name]
    os.chdir(project)
    sys.dont_write_bytecode = True
    sys.path.insert(0, engine)
    from fx_engine import spawn_templates

    failed, total = 0, 0
    missing_roles = sorted(set(DAILY) - spawn_templates.KNOWN_ROLES)
    if missing_roles:
        print("no template for: " + ", ".join(missing_roles))
        return 1
    for role in sorted(spawn_templates.KNOWN_ROLES):
        texts = (spawn_templates.render(role, {}, ignore_unknown=True),
                 spawn_templates.render_body(role, {}, ignore_unknown=True))
        for text in texts:
            gone, checked = absent(project, text)
            total += checked
            if role not in DAILY:
                # Known: these roles also name wiki pages and a preflight script
                # that are not installed.
                gone = [g for g in gone if not g.startswith("wiki/")
                        and g != "scripts/preflight.sh"]
            if gone:
                failed += 1
                print(f"{role}: the prompt names what is not there: {', '.join(sorted(set(gone)))}")
    if not total:
        print("no path found in any prompt; nothing was checked")
        return 1
    print(f"{total} paths checked in {len(spawn_templates.KNOWN_ROLES)} roles")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
