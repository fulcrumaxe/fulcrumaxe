"""Whose state folder is this?

A state folder holds one project's records. Its ``owner-project`` file names that project's main
checkout. In a project install (<project>/.fulcrumaxe/engine) every place that resolves the state
folder asks here first, so a copied project, or a ``state_dir`` (or AUTONOMOUS_TEAM_STATE_DIR)
that names another project's folder, stops instead of writing into the other project's records.

    python3 state_owner.py check <state dir>            # this engine's project may use it?
    python3 state_owner.py mark <state dir>             # and record it, if nobody has
    python3 state_owner.py claim [<state dir>]          # it was moved here; record that
    python3 state_owner.py coldstart <state dir> <project>
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
from pathlib import Path

try:
    from fx_engine import state_dir_config
except ImportError:  # run as a file
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fx_engine import state_dir_config

OWNER = "owner-project"
STAGE = os.sep + "fx-install-stage."  # loop-bootstrap/bootstrap.sh builds an install there


def _git(project: str, *args: str) -> str:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    try:
        done = subprocess.run(["git", "-C", project, *args], capture_output=True, text=True, env=env)
    except OSError:
        return ""
    return done.stdout.strip() if done.returncode == 0 else ""


def main_checkout(path: str) -> str:
    common = _git(path, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return os.path.realpath(os.path.dirname(common) if os.path.basename(common) == ".git" else path)


def _owner(state: str) -> str:
    try:
        with open(os.path.join(state, OWNER), encoding="utf-8") as f:
            return f.readline().strip()
    except (OSError, ValueError):
        return ""


def _repo_named_in(project_json: str) -> str:
    try:
        with open(project_json, encoding="utf-8") as f:
            repo = json.load(f).get("repo")
    except (OSError, ValueError, AttributeError):
        return ""
    return repo.strip().lower() if isinstance(repo, str) else ""


def _project_repo(project: str) -> str:
    """The repository the project's settings name, else the one its origin remote is."""
    found = _repo_named_in(str(state_dir_config.settings_of(project)))
    if found:
        return found
    url = _git(project, "remote", "get-url", "origin")
    match = re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?/?$", url)
    return match.group(1).lower() if match else ""


def _has_records(state: str) -> bool:
    try:
        return any(name != OWNER for name in os.listdir(state))
    except OSError:
        return False


def _claim_command() -> str:
    return f"python3 {Path(__file__).resolve()} claim"


def problem(state: str, project: str) -> str | None:
    """One line saying why *project* must not use *state*, or None. Writes nothing."""
    state, project = os.path.realpath(state), os.path.realpath(project)
    own_it = f'give this project its own "state_dir" in {state_dir_config.settings_of(project)}'
    owner = _owner(state)
    if owner:
        if os.path.realpath(owner) == project:
            return None
        if os.path.isdir(owner):
            return f"state folder {state} belongs to {owner}, not to {project}; {own_it}"
        gone = "an installer's temporary folder that is gone" if STAGE in owner else "which no longer exists"
        return (f"state folder {state} holds {_whose(state)}, recorded for {owner}, {gone}. "
                f"{_if_ours(state, project)}")
    if not _has_records(state):
        return None
    theirs = _repo_named_in(os.path.join(state, "project.json"))
    mine = _project_repo(project)
    if theirs and mine and theirs != mine:
        return f"state folder {state} holds the records of {theirs}, this project is {mine}; {own_it}"
    # The same repository is no proof: a copy of a running project names it too.
    return f"state folder {state} holds {_whose(state)} and no owner yet. {_if_ours(state, project)}"


def _whose(state: str) -> str:
    repo = _repo_named_in(os.path.join(state, "project.json"))
    return f"the records of {repo}" if repo else "records (the folder does not say whose)"


def _if_ours(state: str, project: str) -> str:
    return (f"A copy of a project needs its own \"state_dir\" in {state_dir_config.settings_of(project)}. "
            f"Only if {project} is the project that wrote them (not a copy of it), run: {_claim_command()} {state}")


def _other_project_named(state: str, project: str) -> str:
    """Another existing project the loop snapshot in *state* names, or ""."""
    try:
        with open(os.path.join(state, "loop-snapshot.json"), encoding="utf-8", errors="replace") as f:
            text = f.read(1 << 20)
    except OSError:
        return ""
    for found in re.findall(r"(/[^\"'\s:]+?)/(?:\.fulcrumaxe|\.autonomous-team)/", text):
        other = os.path.realpath(found)
        if other != os.path.realpath(project) and STAGE not in other and os.path.isdir(other):
            return other
    return ""


def _write_owner(state: str, project: str) -> None:
    if STAGE in os.path.realpath(project):
        return  # the installer's working copy is not a project
    tmp = os.path.join(state, f".{OWNER}.{os.getpid()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(os.path.realpath(project) + "\n")
    os.replace(tmp, os.path.join(state, OWNER))


def _disagreement(state: str) -> str | None:
    """A state folder handed in (AUTONOMOUS_TEAM_STATE_DIR, usually left over in a shell) that is
    not the one the project's settings name: neither is picked silently."""
    if os.environ.get("PYTEST_CURRENT_TEST"):
        return None  # tests must point the variable at a scratch folder (state_paths insists)
    named = state_dir_config.configured()
    if named is None or os.path.realpath(named) == os.path.realpath(state):
        return None
    return (f"AUTONOMOUS_TEAM_STATE_DIR is {state}, but {state_dir_config.project_config()} names {named}; "
            "unset the variable (and take it out of your shell profile), or make the two the same")


def check(state: str, project: str) -> str | None:
    """Why this project must not use *state*, or None. Writes nothing: resolving a folder, or
    importing the engine, never records an owner."""
    return _disagreement(state) or problem(state, project)


def mark(state: str, project: str) -> str | None:
    """``check``, then record an unmarked folder as this project's. For a deliberate first use
    (start-the-day; coldstart has its own writer) only."""
    found = check(state, project)
    if found is None and not _owner(state):
        try:
            os.makedirs(state, exist_ok=True)
            _write_owner(state, project)
        except OSError:
            pass  # a folder nothing can be written to needs no mark
    return found


def claim(state: str, project: str) -> str | None:
    """Record *project* as the owner: for a moved project, or records that do not say whose."""
    owner = _owner(state)
    if owner and os.path.isdir(owner) and os.path.realpath(owner) != os.path.realpath(project):
        return f"state folder {state} belongs to {owner}, which exists; not claimed"
    # A mark left by an installer says nothing about whose records these are.
    if not owner or STAGE in owner:
        theirs, mine = _repo_named_in(os.path.join(state, "project.json")), _project_repo(project)
        if theirs and mine and theirs != mine:
            return f"state folder {state} holds the records of {theirs}, this project is {mine}; not claimed"
        other = _other_project_named(state, project)
        if other:
            return (f"state folder {state} holds {_whose(state)}, and they name {other}, which exists; "
                    "not claimed. A copy needs its own state folder")
    os.makedirs(state, exist_ok=True)
    _write_owner(state, project)
    return None


def _this_project() -> str:
    from fx_engine import project_paths

    return project_paths.trusted_main_root()


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    found: str | None
    if command == "check" and len(args) == 1:
        found = check(args[0], _this_project()) if state_dir_config.installed_in_project() else None
    elif command == "mark" and len(args) == 1:
        found = mark(args[0], _this_project()) if state_dir_config.installed_in_project() else None
    elif command == "claim" and len(args) <= 1:
        project = _this_project()
        state = args[0] if args else str(state_dir_config.configured() or "")
        found = claim(state, project) if state else "no state folder is configured for this project"
        if not found:
            print(f"{state} is now recorded for {os.path.realpath(project)}")
    elif command == "coldstart" and len(args) == 2:
        found = problem(args[0], main_checkout(args[1]))
    else:
        print(__doc__, file=sys.stderr)
        return 2
    if found:
        print(f"ERROR: {found}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
