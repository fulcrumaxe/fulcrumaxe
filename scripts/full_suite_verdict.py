#!/usr/bin/env python3
"""Pass or fail for a full-suite run (.github/workflows/full-suite.yml).

It fails on a failed or errored test, on a run that did not finish, and on far
fewer collected tests than the last green run: tests that stop being collected
do not fail by themselves. Each reason is printed as a GitHub annotation, which
is what the start of the day reads.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

# Used when there is no earlier report (first run, or it has expired).
FLOOR = 12700
# How many tests may disappear between two runs before somebody has to look.
MAY_DROP = 100
ANNOTATIONS = 10


def read_junit(path: Path):
    """(collected, names of failed or errored tests), or None without a report."""
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError):
        return None
    cases = list(root.iter("testcase"))
    bad = [f"{c.get('classname', '')}::{c.get('name', '')}" for c in cases
           if c.find("failure") is not None or c.find("error") is not None]
    return len(cases), bad


def finished(records: Path) -> bool:
    try:
        newest = sorted(records.glob("*.json"))[-1]
        return json.loads(newest.read_text())["complete"] is True
    except (IndexError, OSError, ValueError, KeyError):
        return False


def reasons(run: Path, last: Path, accept_drop: bool) -> list[str]:
    report = read_junit(run / "junit.xml")
    if report is None or not finished(run / "records"):
        return ["the run did not finish"]
    collected, bad = report
    # On one line each: a test name must not start a workflow command of its own.
    out = ["".join(c if c.isprintable() else " " for c in name) for name in bad]
    before = read_junit(last)
    least = before[0] - MAY_DROP if before else FLOOR
    print(f"collected {collected}, at least {least} expected, {len(bad)} failed or errored")
    if collected < least and not accept_drop:
        out.insert(0, f"only {collected} tests collected, expected at least {least}")
    return out


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("run", type=Path, help="folder with junit.xml and records/")
    parser.add_argument("--last", type=Path, required=True, help="the last green run's junit.xml")
    args = parser.parse_args(argv)
    found = reasons(args.run, args.last, os.environ.get("ACCEPT_DROP") == "true")
    for line in found[:ANNOTATIONS]:
        print("::error title=full-suite::" + line.replace("%", "%25"))
    for line in found[ANNOTATIONS:]:
        print("  " + line)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
