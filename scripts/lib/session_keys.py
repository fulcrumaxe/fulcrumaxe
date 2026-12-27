#!/usr/bin/env python3
"""Once a day, one warning when the session's environment holds likely keys.

    session_keys.py <marker-file>

Agents started with the Agent tool see the same environment as the terminal the
session was started from. This prints names only, changes nothing about that
environment and never fails the start of day.
"""

import datetime
import os
import re
import sys
from urllib.parse import urlsplit

LIKELY = re.compile(
    r".*(_API_KEY|_SECRET|SECRET_KEY|_TOKEN|_PRIVATE_KEY|_ACCESS_KEY|PASSWORD|PASSPHRASE|CREDENTIALS|LICENSE_KEY)"
    r"|(.*_)?(URL|URI)")
# The logins the session itself runs on.
NORMAL = {"GH_TOKEN", "GITHUB_TOKEN"}
# Can be the person's own Claude login: said, but never put in the unset command.
CLAUDE_LOGINS = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")
NOT_A_SECRET = {"true", "false", "yes", "no", "none", "null"}


def holds_a_secret(name, value):
    value = value.strip()
    if not value or value.lower() in NOT_A_SECRET:
        return False
    if value.isdigit() and not name.endswith(("PASSWORD", "PASSPHRASE")):
        return False
    if name.endswith(("URL", "URI")):
        # An address without a password is not a key.
        try:
            return bool(urlsplit(value).password) or "password=" in value
        except ValueError:
            return True
    # A path to something on this computer is not the key itself.
    return not (value.startswith("/") and os.path.exists(value))


def likely_keys(environ):
    return sorted(
        name
        for name, value in environ.items()
        if name not in NORMAL
        and not name.startswith("CLAUDE_CODE_")
        and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name)
        and LIKELY.fullmatch(name)
        and holds_a_secret(name, value)
    )


def main(argv):
    names = likely_keys(os.environ)
    if not names:
        return
    marker = argv[1]
    today = datetime.date.today().isoformat()
    try:
        with open(marker, encoding="utf-8") as fh:
            if fh.read().strip() == today:
                return
    except OSError:
        pass
    others = [name for name in names if name not in CLAUDE_LOGINS]
    if others:
        unset = " ".join(f"-u {name}" for name in others)
        print(f"  [WARN] Agents in this session can read keys, for example: {', '.join(others)}")
        print(f"  Run: env {unset} claude    (after closing this session, to start a clean one)")
    for name in names:
        if name in CLAUDE_LOGINS:
            print(f"  [WARN] {name} is set and agents can read it. It may be your Claude login: you decide.")
    try:
        with open(marker, "w", encoding="utf-8") as fh:
            fh.write(today + "\n")
    except OSError:
        pass  # warn again next time


if __name__ == "__main__":
    main(sys.argv)
