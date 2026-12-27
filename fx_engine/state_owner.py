"""Whose state folder is this?

A state folder holds one project's records. Its ``owner-project`` file names that project's main
checkout. In a project install (<project>/.fulcrumaxe/engine) every place that resolves the state
folder asks here first, so a copied project, or a ``state_dir`` (or AUTONOMOUS_TEAM_STATE_DIR)
that names another project's folder, stops instead of writing into the other project's records.

    python3 state_owner.py check <state dir>            # this engine's project may use it?
    python3 state_owner.py mark <state dir>             # and record it, if it holds no records
    python3 state_owner.py claim [--here] [<state dir>]  # a person: record this project as owner
    python3 state_owner.py coldstart <state dir> <project>
    python3 state_owner.py record <state dir> <project>  # coldstart, after the check above
    python3 state_owner.py explain <project>            # why an update keeps no record links
"""
from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

try:
    from fx_engine import state_dir_config, state_mode
except ImportError:  # run as a file
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from fx_engine import state_dir_config, state_mode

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
    """A file or a link anywhere in it, the owner record aside; empty folders are not records."""
    for base, dirs, files in os.walk(state):
        if any(f != OWNER or base != state for f in files) or any(os.path.islink(os.path.join(base, d)) for d in dirs):
            return True
    return False


def _claim_command(state: str, project: str) -> str:
    # This file, wherever it is: during an update it is the downloaded engine's, and the
    # project's own engine may be too old to have one.
    return (f"cd {shlex.quote(project)} && python3 {shlex.quote(str(Path(__file__).resolve()))} "
            f"claim --here {shlex.quote(state)}")


def problem(state: str, project: str) -> str | None:
    """One line saying why *project* must not use *state*, or None. Writes nothing."""
    state, project = os.path.realpath(state), os.path.realpath(project)
    own_it = f'give this project its own "state_dir" in {state_dir_config.settings_of(project)}'
    owner = _owner(state)
    if owner:
        if os.path.realpath(owner) == project:
            return None
        if os.path.isdir(owner):
            return (f"state folder {state} belongs to {owner}, not to {project}; {own_it}. If {owner} claimed it "
                    "by mistake, a person has to decide whose records these are; do not take the folder over")
        gone = "an installer's temporary folder that is gone" if STAGE in owner else "which no longer exists"
        return (f"state folder {state} holds {_whose(state)}, recorded for {owner}, {gone}. "
                f"{_if_ours(state, project)}")
    if not _has_records(state):
        return None
    theirs = _repo_named_in(os.path.join(state, "project.json"))
    mine = _project_repo(project)
    if theirs and mine and theirs != mine:
        return f"state folder {state} holds the records of {theirs}, this project is {mine}; {own_it}"
    if theirs and theirs == mine and not os.path.isdir(os.path.join(project, ".fulcrumaxe", "engine")):
        return None  # an engine at the project root keeps running as it did (coldstart asks here)
    # The same repository is no proof: a copy of a running project names it too.
    return f"state folder {state} holds {_whose(state)} and no owner yet. {_if_ours(state, project)}"


def _whose(state: str) -> str:
    repo = _repo_named_in(os.path.join(state, "project.json"))
    whose = f"the records of {repo}" if repo else "records (the folder does not say whose)"
    written = _paths_named(state)
    return f"{whose}, written from {written[0]}" if written else whose


def _paths_named(state: str) -> list[str]:
    """The project folders the loop snapshot in *state* names, gone ones included."""
    try:
        with open(os.path.join(state, "loop-snapshot.json"), encoding="utf-8", errors="replace") as f:
            text = f.read(1 << 20)
    except OSError:
        return []
    found = []
    for chunk in re.findall(r"(/[^\"':\n]*?)/(?:\.fulcrumaxe|\.autonomous-team)/", text):
        # A project path may hold spaces, and a message may hold a command in front of it:
        # take the longest reading that exists, else the last one.
        readings = [chunk] + [chunk[m.end():] for m in re.finditer(r"[\s=>(](?=/)", chunk)]
        found.append(next((p for p in readings if os.path.isdir(p)), readings[-1]))
    # And every path without a space, wherever it stands on the line.
    found += re.findall(r"(/[^\"'\s:=>(]+?)/(?:\.fulcrumaxe|\.autonomous-team)/", text)
    return list(dict.fromkeys(os.path.realpath(p) for p in found if STAGE not in p))


def _if_ours(state: str, project: str) -> str:
    return (f"A copy of a project needs its own \"state_dir\" in {state_dir_config.settings_of(project)}. "
            f"A person decides this; no agent or script runs it by itself. It records {project} as the owner, in "
            f"{os.path.join(state, OWNER)}. Only if {project} is the project that really owns these records "
            f"(not a copy of it), run: {_claim_command(state, project)}")


def _other_project_named(state: str, project: str) -> str:
    """Another existing project the loop snapshot in *state* names, or ""."""
    mine = os.path.realpath(project)
    return next((p for p in _paths_named(state) if p != mine and os.path.isdir(p)), "")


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
    # A test running in this process must point the variable at a scratch folder (state_paths
    # insists). The variable alone, left in a shell, lets nothing through.
    if os.environ.get("PYTEST_CURRENT_TEST") and "pytest" in sys.modules:
        return None
    named = state_dir_config.configured()
    if named is None or os.path.realpath(named) == os.path.realpath(state):
        return None
    return (f"AUTONOMOUS_TEAM_STATE_DIR is {state}, but {state_dir_config.project_config()} names {named}; "
            "unset the variable (and take it out of your shell profile), or make the two the same")


def check(state: str, project: str) -> str | None:
    """Why this project must not use *state*, or None. Writes nothing: resolving a folder, or
    importing the engine, never records an owner."""
    return _disagreement(state) or problem(state, project)


def record_if_new(state: str, project: str) -> None:
    """The one rule for recording an owner without a person: nobody is recorded yet and the
    folder holds no records. Which project existing records belong to is never guessed."""
    if not _owner(state) and not _has_records(state):
        try:
            _write_owner(state, main_checkout(project))
        except OSError:
            pass  # a folder nothing can be written to needs no mark


def mark(state: str, project: str) -> str | None:
    """``check``, then ``record_if_new``. For a deliberate first use (start-the-day) only."""
    found = check(state, project)
    if found is None:
        try:
            state_mode.ensure(state)
        except OSError:
            return found
        record_if_new(state, project)
    return found


def _note_unowned(state: str, project: str) -> None:
    """Say so when records have no owner. The day goes on; only an update needs one."""
    if os.path.isdir(state) and not _owner(state) and _has_records(state):
        state, project = os.path.realpath(state), main_checkout(project)
        print(f"NOTE: the state folder {state} has no recorded owner, and an update of this engine "
              f"needs one. {_if_ours(state, project)}")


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
    print(f"recording {os.path.realpath(project)} as the owner of {os.path.realpath(state)}")
    state_mode.ensure(state)
    _write_owner(state, project)
    return None


def _claim_here(state: str) -> tuple[str, str | None]:
    """(project, why not) for ``claim --here``: the project the command is run in, which must
    itself use that folder."""
    project = main_checkout(os.getcwd())
    named = ""
    try:
        pj = state_dir_config.settings_of(project)
        named = os.path.expanduser(json.loads(pj.read_text(encoding="utf-8"))["state_dir"])
    except (OSError, ValueError, KeyError, TypeError):
        pass
    links = [os.path.join(project, ".autonomous-team", n) for n in RECORD_LINKS]
    real = os.path.realpath(state)
    if (named and os.path.realpath(named) == real) or any(
            os.path.islink(p) and os.path.dirname(os.path.realpath(p)) == real for p in links):
        return project, None
    return project, f"{project} does not use the state folder {real}; run this in the project that does"


def _already_uses(state: str, project: str) -> str | None:
    """A project install that already names a folder is not moved to another by a coldstart."""
    if not os.path.isdir(os.path.join(project, ".fulcrumaxe", "engine")):
        return None
    pj = state_dir_config.settings_of(project)
    try:
        named = os.path.expanduser(json.loads(pj.read_text(encoding="utf-8"))["state_dir"])
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not os.path.isabs(named) or os.path.realpath(named) == os.path.realpath(state):
        return None
    # A copy of a project still names the original's folder: never suggest that name to it.
    found = problem(named, project)
    if found:
        return f"{found}. Nothing was changed."
    name = re.fullmatch(r"\.(.+)-state", os.path.basename(named))
    same = f"run coldstart with --name {name.group(1)}" if name else "leave --name as it was"
    return (f'this project already uses the state folder {named} ("state_dir" in {pj}), not {state}. '
            f"To keep it, {same}; to move to a new one, change \"state_dir\" there first. Nothing was changed.")


RECORD_LINKS = ("state.db", "stats.duckdb", "audit.jsonl")  # the links coldstart makes


def own_links(project: str, judged_as: str | None = None) -> list[str]:
    """Coldstart's links in this project that still lead into its own state folder.

    The installer never writes these names, so it may leave such a link where it is.
    Only the link's name and target are looked at. The folder must be recorded as
    this project's: with no record, a copy of a project would keep links that write
    into the original's records. ``judged_as`` is for an update's preview: the links are
    those of its temporary copy, the owner is judged for the project it was copied from.
    """
    try:
        pj = state_dir_config.settings_of(project)
        state = os.path.expanduser(json.loads(pj.read_text(encoding="utf-8"))["state_dir"])
        owner = _owner(state)
    except (OSError, ValueError, KeyError, TypeError):
        return []
    if not owner or os.path.realpath(owner) != main_checkout(judged_as or project):
        return []
    own = []
    for name in RECORD_LINKS:
        link = os.path.join(project, ".autonomous-team", name)
        if not os.path.islink(link):
            continue
        dest = os.readlink(link)
        if (os.path.isabs(dest) and os.path.basename(dest) == name
                and os.path.realpath(os.path.dirname(dest)) == os.path.realpath(state)):
            own.append(f".autonomous-team/{name}")
    return own


def _this_project() -> str:
    from fx_engine import project_paths

    return project_paths.trusted_main_root()


def main(argv: list[str]) -> int:
    command, args = (argv[0], argv[1:]) if argv else ("", [])
    found: str | None
    if command == "check" and len(args) == 1:
        found = check(args[0], _this_project()) if state_dir_config.installed_in_project() else None
    elif command == "mark" and len(args) == 1:
        if state_dir_config.installed_in_project():
            found = mark(args[0], _this_project())
        else:
            record_if_new(args[0], _this_project()) if os.path.isdir(args[0]) else None
            _note_unowned(args[0], _this_project())
            found = None
    elif command == "record" and len(args) == 2:
        project = main_checkout(args[1])
        record_if_new(args[0], project)
        _note_unowned(args[0], project)
        return 0
    elif command == "explain" and len(args) == 1:
        project = main_checkout(args[0])
        try:
            pj = state_dir_config.settings_of(project)
            state = os.path.realpath(os.path.expanduser(json.loads(pj.read_text(encoding="utf-8"))["state_dir"]))
        except (OSError, ValueError, KeyError, TypeError):
            print(f'{state_dir_config.settings_of(project)} names no "state_dir", so no record link is this project\'s. '
                  'Add "state_dir", the folder the links lead into, to that file (or run coldstart again) and repeat.')
            return 0
        owner = _owner(state)
        if not owner:
            print(f"The state folder {state} has no recorded owner (an engine from before owner records wrote "
                  f"none, so this is needed once). {_if_ours(state, project)}")
        elif os.path.realpath(owner) != project:
            print(problem(state, project))
        return 0
    elif command == "own-links" and len(args) in (1, 2):
        for link in own_links(*args):
            print(link)
        return 0
    elif command == "advise" and not args:
        # For the end of an update: say now what the next start would stop on.
        named = state_dir_config.configured() if state_dir_config.installed_in_project() else None
        found = problem(str(named), _this_project()) if named else None
        if found:
            print(f"BEFORE THE NEXT START: {found}")
        return 0
    elif command == "claim" and len(args) <= 1 + ("--here" in args):
        rest = [a for a in args if a != "--here"]
        if "--here" in args and rest:
            state = rest[0]
            project, found = _claim_here(state)
        else:
            project = _this_project()
            state = rest[0] if rest else str(state_dir_config.configured() or "")
            found = None if state else "no state folder is configured for this project"
        found = found or claim(state, project)
        if not found:
            print(f"{state} is now recorded for {os.path.realpath(project)}")
    elif command == "coldstart" and len(args) == 2:
        project = main_checkout(args[1])
        other = _already_uses(args[0], project)
        if other:
            print(f"ERROR: {other}", file=sys.stderr)
            return 3
        found = problem(args[0], project)
    else:
        print(__doc__, file=sys.stderr)
        return 2
    if found:
        print(f"ERROR: {found}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
