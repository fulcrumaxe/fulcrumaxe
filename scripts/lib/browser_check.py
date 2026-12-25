#!/usr/bin/env python3
"""The browser server a project needs for looks at its screens.

PROJECT may be left out: it is then the project this engine belongs to.

    browser_check.py offer PROJECT     ask once whether the project has screens
    browser_check.py on PROJECT        add the server to PROJECT/.mcp.json
    browser_check.py missing PROJECT   warn when a project said yes and lacks it
    browser_check.py remove PROJECT [--dry-run]
                                       take out only what `on` put in

The server is merged into .mcp.json by name and an entry that is already there
is never changed. What was added is recorded in .autonomous-team/config.json
under "browser_check", which also holds the answer to the question and, for the
browser-tester, the optional "start" command and "url" of the app.
"""

import json
import os
import re
import shlex
import shutil
import sys
import tempfile

NAME = "chrome-devtools"
PACKAGE = "chrome-devtools-mcp@1.17.0"
# The last two turn off what the server would send to Google: usage statistics,
# and page addresses looked up by its performance tools.
ARGS = ["-y", PACKAGE, "--headless", "--isolated", "--no-usage-statistics", "--no-performance-crux"]
CONFIG = os.path.join(".autonomous-team", "config.json")
# Where the server finds Chrome by itself.
USUAL_CHROME = ("/opt/google/chrome/chrome", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
OTHER_CHROME = ("/run/current-system/sw/bin/google-chrome",)
CHROME_NAMES = ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser")


class Refused(Exception):
    pass


def chrome_args():
    """Extra arguments naming Chrome, and a line for the person when there is one to say.

    A path is named only where the server cannot find Chrome by itself: it goes
    into .mcp.json, which is committed.
    """
    if any(os.path.exists(path) for path in USUAL_CHROME):
        return [], ""
    found = next((path for path in OTHER_CHROME if os.path.exists(path)), None)
    for name in CHROME_NAMES:
        found = found or shutil.which(name)
    if not found:
        return [], "No Chrome was found on this computer; install it before the first look."
    return ["--executablePath", found], (
        f"The server cannot find Chrome at {found} by itself, so .mcp.json names that path "
        "and the path is committed with the file.")


def entry():
    extra, note = chrome_args()
    return {"command": "npx", "args": ARGS + extra}, note


def read_json(path):
    """The object in `path`, or None when there is no file."""
    if os.path.islink(path) or (os.path.exists(path) and not os.path.isfile(path)):
        raise Refused(f"{path} is a link or not a plain file; left untouched.")
    if not os.path.exists(path):
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, RecursionError) as exc:
        raise Refused(f"cannot read {path} ({exc}); left untouched.")
    if not isinstance(data, dict):
        raise Refused(f"{path} does not hold an object; left untouched.")
    return data


def write_json(path, data):
    folder = os.path.dirname(path)
    if os.path.islink(folder):
        raise Refused(f"{folder} is a link; left untouched.")
    os.makedirs(folder, exist_ok=True)
    mode = os.stat(path).st_mode & 0o777 if os.path.exists(path) else 0o644
    indent = 2
    if os.path.exists(path):  # keep the person's own indentation
        with open(path, encoding="utf-8") as current:
            first = re.search(r"^([ \t]+)\S", current.read(), re.MULTILINE)
        indent = first.group(1) if first else indent
    handle, temp = tempfile.mkstemp(dir=folder, prefix=".browser-check.")
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as out:
            json.dump(data, out, indent=indent, ensure_ascii=False)
            out.write("\n")
        os.chmod(temp, mode)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def servers(project):
    data = read_json(os.path.join(project, ".mcp.json"))
    have = (data or {}).get("mcpServers", {})
    if not isinstance(have, dict):
        raise Refused(f"{project}/.mcp.json: \"mcpServers\" is not an object; left untouched.")
    return data, have


def setting(project):
    value = (read_json(os.path.join(project, CONFIG)) or {}).get("browser_check")
    return value if isinstance(value, dict) else None


def record(project, **values):
    path = os.path.join(project, CONFIG)
    config = read_json(path) or {}
    current = config.get("browser_check")
    config["browser_check"] = dict(current if isinstance(current, dict) else {}, **values)
    write_json(path, config)


def command(project, verb, shown=None):
    """The line a person runs, with the project's own copy of this script.

    `shown` is the project's real path when `project` is the installer's staged copy.
    """
    for inside in (".fulcrumaxe/engine/scripts/lib/browser_check.py", "scripts/lib/browser_check.py"):
        if os.path.isfile(os.path.join(project, inside)):
            script = os.path.join(shown or project, inside)
            break
    else:
        script = os.path.abspath(__file__)
    return f"python3 -I {shlex.quote(script)} {verb} {shlex.quote(shown or project)}"


def turn_on(project):
    setting(project)  # refuse before writing anything
    data, have = servers(project)
    if NAME in have:
        record(project, enabled=True)
        print(f"Browser checks: .mcp.json already has a {NAME} server; it is left as it is.")
        return
    new, note = entry()
    created = data is None
    data = data or {}
    data["mcpServers"] = dict(have, **{NAME: new})
    write_json(os.path.join(project, ".mcp.json"), data)
    record(project, enabled=True, added=new, created_file=created)
    print(f"Browser checks are on: added the {NAME} server ({PACKAGE}) to .mcp.json.")
    print("  A session started from now on asks you once to approve it.")
    if note:
        print(f"  {note}")


def offer(project, shown=None):
    if setting(project) is not None or NAME in servers(project)[1]:
        return
    asked = (sys.stdin.isatty() and os.environ.get("COLDSTART_AGENT_DRIVEN") != "1"
             and os.environ.get("COLDSTART_HALT_NONINTERACTIVE") != "1")
    if asked:
        try:
            answer = input("Does this project have screens to check in a browser? [y/N]: ").strip().lower()
        except (EOFError, KeyboardInterrupt):
            print()
            asked = False
    if not asked:
        print("Browser checks are off. If this project has screens, turn them on with:")
        print(f"  {command(project, 'on', shown)}")
    elif answer in ("y", "yes"):
        turn_on(project)
    else:
        record(project, enabled=False)
        print(f"Browser checks stay off. To turn them on later: {command(project, 'on', shown)}")


def missing(project):
    """Status 3 and a warning when the project said yes and has no server."""
    value = setting(project)
    if not value or value.get("enabled") is not True or NAME in servers(project)[1]:
        return 0
    new, _ = entry()
    run = " ".join(shlex.quote(part) for part in [new["command"], *new["args"]])
    print("  [WARN] This project's screens are to be checked in a browser, but the browser server is missing.")
    print(f"         Run, in {project}: claude mcp add -s project {NAME} -- {run}")
    return 3


def remove(project, dry_run):
    value = setting(project)
    if not value or "added" not in value:
        return
    data, have = servers(project)
    if NAME not in have:
        return
    if have[NAME] != value["added"]:
        print(f"  kept (edited): the {NAME} server in .mcp.json")
        return
    print(f"{'would take' if dry_run else 'taking'} the {NAME} server the engine added out of .mcp.json")
    if dry_run:
        return
    del have[NAME]
    path = os.path.join(project, ".mcp.json")
    if value.get("created_file") and not have and set(data) == {"mcpServers"}:
        os.unlink(path)
    else:
        data["mcpServers"] = have
        write_json(path, data)
    config_path = os.path.join(project, CONFIG)
    config = read_json(config_path)
    del config["browser_check"]["added"]
    config["browser_check"].pop("created_file", None)
    config["browser_check"]["enabled"] = False
    write_json(config_path, config)


def this_project():
    """The engine's shared resolver says which project this is."""
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    from fx_engine import project_paths

    try:
        return project_paths.root()
    except Exception as exc:  # no project here, or a broken install record
        raise Refused(str(exc))


def main(argv):
    if len(argv) < 2 or argv[1] not in ("offer", "on", "missing", "remove"):
        print(__doc__, file=sys.stderr)
        return 2
    verb = argv[1]
    try:
        project = os.path.abspath(argv[2] if len(argv) > 2 else this_project())
        if not os.path.isdir(os.path.join(project, ".autonomous-team")):
            raise Refused(f"{project} has no engine install (no .autonomous-team folder).")
        if verb == "offer":
            offer(project, argv[3] if len(argv) > 3 else None)
        elif verb == "on":
            turn_on(project)
            print(f"Commit .mcp.json and {CONFIG} with your next commit.")
        elif verb == "missing":
            return missing(project)
        else:
            remove(project, "--dry-run" in argv[3:])
    except (Refused, OSError) as exc:
        print(f"Browser checks: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
