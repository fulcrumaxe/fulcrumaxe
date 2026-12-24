"""This project's 5-minute snapshot refresh timer (systemd user units).

The unit names carry the project key, so two projects each have their own. A
unit is only ever stopped, rewritten or removed when it can be shown to be this
project's: it records its project, or it runs this engine's refresh script, or
its project folder is gone and the state folder it used is now recorded as ours
(a moved project). Anything else is left alone.

    python3 snapshot_timer.py name | install | uninstall
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

if __package__ in (None, ""):
    # Run as a file: this engine's own modules, whatever a PYTHONPATH names.
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from fx_engine import project_key, state_owner  # noqa: E402

STEM = "loop-snapshot-refresh"
SCRIPT = "scripts/refresh-loop-snapshot.sh"
ENGINE = Path(__file__).resolve().parent.parent  # <project>/.fulcrumaxe/engine, or the project itself


def name() -> str:
    return f"{STEM}-{project_key.key()}"


def unit_dir() -> Path:
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return Path(base) / "systemd" / "user"


def _recorded(text: str, field: str) -> str:
    found = re.search(rf"^# {field}=(.*)$", text, re.MULTILINE)
    return found.group(1).strip() if found else ""


def ownership(text: str) -> str:
    """"mine", "other" (another existing project's), or "unknown"."""
    root = project_key.project_root()
    theirs = _recorded(text, "fx-project")
    if theirs:
        if theirs == root:
            return "mine"
        if os.path.isdir(theirs):
            return "other"
        state = _recorded(text, "fx-state")
        owner = state_owner._owner(state) if state else ""
        return "mine" if owner and os.path.realpath(owner) == root else "unknown"
    # A unit from before the records: told by the script it runs.
    script = os.path.join(str(ENGINE), SCRIPT)
    if re.search(rf"(?<![^\s\"'=]){re.escape(script)}(?![^\s\"'])", text):
        return "mine"
    other = re.search(rf"(?<![^\s\"'=])(/[^\"'\n]*?)/{re.escape(SCRIPT)}", text)
    return "other" if other and os.path.isdir(other.group(1)) else "unknown"


def _units() -> list[tuple[str, str]]:
    found = []
    for path in sorted(unit_dir().glob(f"{STEM}*.service")):
        try:
            found.append((path.stem, path.read_text(encoding="utf-8", errors="replace")))
        except OSError:
            continue
    return found


def _systemctl(*args: str, check: bool = True) -> None:
    subprocess.run(["systemctl", "--user", *args], check=check)


def _remove(stem: str) -> None:
    _systemctl("disable", "--now", f"{stem}.timer", check=False)
    for suffix in (".timer", ".service"):
        (unit_dir() / f"{stem}{suffix}").unlink(missing_ok=True)


def _sweep(keep: str) -> int:
    """Remove this project's units other than *keep*; name the ones nobody can be shown to own."""
    removed = 0
    for stem, text in _units():
        whose = ownership(text)
        if whose == "mine" and stem != keep:
            _remove(stem)
            removed += 1
            print(f"install-snapshot-timer: removed {stem}.timer, an older timer of this project")
        elif whose == "unknown" and stem != keep:
            print(f"install-snapshot-timer: left {stem}.timer alone, nothing shows it is this project's; "
                  f"if it is, remove it with: systemctl --user disable --now {stem}.timer")
    return removed


def _quoted(value: str) -> str:
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%") + '"'


def units() -> tuple[str, str]:
    """The service and timer texts."""
    from fx_engine import state_paths

    root = project_key.project_root()
    script = os.path.join(str(ENGINE), SCRIPT)
    env = [f"Environment={_quoted('PATH=' + os.environ.get('PATH', os.defpath))}"]
    if os.environ.get("AUTONOMOUS_TEAM_STATE_DIR"):
        env.append(f"Environment={_quoted('AUTONOMOUS_TEAM_STATE_DIR=' + os.environ['AUTONOMOUS_TEAM_STATE_DIR'])}")
    service = "\n".join([
        f"# fx-project={root}",
        f"# fx-state={state_paths.STATE_DIR}",
        "[Unit]",
        f"Description=Refresh the loop snapshot of {root.replace('%', '%%')}",
        "",
        "[Service]",
        "Type=oneshot",
        *env,
        f"ExecStart=/usr/bin/env bash {_quoted(script)}",
        "",
    ])
    timer = "\n".join([
        "[Unit]",
        f"Description=Every 5 minutes: loop snapshot of {root.replace('%', '%%')}",
        "",
        "[Timer]",
        "OnActiveSec=10s",
        "OnUnitActiveSec=5min",
        "",
        "[Install]",
        "WantedBy=timers.target",
        "",
    ])
    return service, timer


def install() -> None:
    mine = name()
    service, timer = units()  # before anything is removed: a stop here leaves the old timer running
    _sweep(keep=mine)
    dest = unit_dir()
    dest.mkdir(parents=True, exist_ok=True)
    (dest / f"{mine}.service").write_text(service, encoding="utf-8")
    (dest / f"{mine}.timer").write_text(timer, encoding="utf-8")
    _systemctl("daemon-reload")
    _systemctl("enable", "--now", f"{mine}.timer")
    print(f"install-snapshot-timer: {mine}.timer installed and active")


def uninstall() -> None:
    removed = 0
    for stem, text in _units():
        if ownership(text) == "mine":
            _remove(stem)
            removed += 1
            print(f"install-snapshot-timer: removed {stem}.timer")
    if removed:
        _systemctl("daemon-reload")
    else:
        print("install-snapshot-timer: this project has no timer installed")


if __name__ == "__main__":
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    if command == "name":
        print(name())
    elif command in ("install", "uninstall"):
        if not shutil.which("systemctl"):
            sys.exit("install-snapshot-timer: systemctl not found, so there is no user timer on this system. "
                     f"Call {SCRIPT} at least every 10 minutes some other way.")
        install() if command == "install" else uninstall()
    else:
        sys.exit("usage: snapshot_timer.py name|install|uninstall")
