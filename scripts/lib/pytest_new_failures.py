#!/usr/bin/env python3
"""Which failing tests are new against the merge base.

    pytest_new_failures.py <pr junit xml> <base junit xml> <base exit code>

For a PR run that ended with exit 1. Prints one JSON object. Exit 0: every
failing id also fails on the base. Exit 1: some are new. Exit 2: it cannot be
told (no base run, a run that did not finish, a report that cannot be read or
that names no failure although the run failed).
"""
from __future__ import annotations

import json
import sys
import xml.etree.ElementTree as ET


def failing(path: str, code: str) -> set[str] | None:
    if code not in ("0", "1"):
        return None
    try:
        root = ET.parse(path).getroot()
    except (OSError, ET.ParseError):
        return None
    ids = {
        f"{case.get('classname') or ''}::{case.get('name') or ''}"
        for case in root.iter("testcase")
        if case.find("failure") is not None or case.find("error") is not None
    }
    return ids if (code == "0") == (not ids) else None


def main(pr_xml: str, base_xml: str, base_code: str) -> int:
    pr, base = failing(pr_xml, "1"), failing(base_xml, base_code)
    if pr is None or base is None:
        print(json.dumps({"reason": "incomplete", "of": "pr" if pr is None else "base"}))
        return 2
    new = sorted(pr - base)
    print(json.dumps({"pr_failing": len(pr), "base_failing": len(base),
                      "new_failures_count": len(new), "new_failures": new[:50]}))
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
