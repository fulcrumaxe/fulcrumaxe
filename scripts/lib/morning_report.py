#!/usr/bin/env python3
"""The morning report: the result first, from the full log of start-the-day.sh.

Usage: morning_report.py <full-log> [the arguments start-the-day.sh got]

Prints at most about 30 lines: what to do next, the plan, open pull requests,
ready Discussions, real problems, and where the full log is. A number that
cannot be right (a usage above 100%) and a status word such as GREEN are not
repeated here; both stay readable, or are blanked, in the log.
"""

import re
import sys

# Lines that look like problems and are normal on a new or idle project.
NOISE = ("loop-metrics.jsonl", "metric_event", "loop-snapshot-refresh.timer", "Loop snapshot",
         "/health/loop", "symlinks found", "Less than 4")
PROBLEM = re.compile(r"⚠️|🔴|❌|\[WARN\]|\[ASK\]|^warn:|^\s*Not pulled:|^Two repositories:|^\[tests\]")
TITLE = "Team Lead — Start the Day"


def block(lines, start):
    """The indented lines that follow the first line holding `start`, up to a blank one."""
    for i, line in enumerate(lines):
        if start in line:
            out = []
            for follow in lines[i + 1:]:
                if not follow.strip():
                    break
                out.append(follow.strip())
            return out
    return None


def plan_of(lines):
    """The plan's file name and its open items: unticked boxes, or bullets that name work."""
    name, items, inside = "", [], False
    for line in lines:
        if line.startswith("## 4."):
            inside = True
        elif line.startswith("## 5."):
            break
        elif inside:
            text = line.strip()
            if text.startswith("Plan: "):
                name = text[len("Plan: "):]
            elif re.match(r"- \[ \] ", text) or re.match(r"(-|\d+\.) .*(D#\d+|PR #\d+|#\d+:)", text):
                items.append(text)
    return name, list(dict.fromkeys(items))


def problems_of(lines):
    """Each problem line, with the "Run:" line that fixes it when one follows."""
    found = []
    part = "before"
    for i, line in enumerate(lines):
        if line.startswith("## 4."):
            part = "plan"
        elif line.startswith("## 5."):
            part = "after"
        # The plan's own lines are not problems.
        if part == "plan" or not PROBLEM.search(line) or (part == "before" and any(w in line for w in NOISE)):
            continue
        text = line.strip()
        if i + 1 < len(lines) and lines[i + 1].strip().startswith("Run: "):
            text += "\n    " + lines[i + 1].strip()
        found.append(text)
    # The project's own scripts come late in the log: first here, so the cap never hides them.
    return sorted(dict.fromkeys(found), key=lambda p: not ("project hook " in p or "[WARN] project_hooks." in p))


def some(items, most):
    # A command, or the test setting to add, is printed whole: a cut one cannot be used.
    shown = []
    for item in items[:most]:
        first, *rest = item.split("\n")
        shown.append("  " + "\n".join([first if first.startswith("[tests]") else first[:150], *rest]))
    if len(items) > most:
        shown.append(f"  ... and {len(items) - most} more in the full log")
    return shown


def report(text, path, args):
    lines = text.splitlines()
    if TITLE not in text:
        return None
    swept = "--no-sweeps" not in args
    prs = block(lines, "  Open PRs:")
    ready_block = block(lines, "SPEC_READY Discussions (count):")
    pr_rows = [row for row in prs or [] if row.startswith("#")]
    ready = 0
    for row in ready_block or []:
        match = re.match(r"(\d+) SPEC_READY \(spawnable\)", row)
        if match:
            ready = int(match.group(1))
    pr_unread = swept and (prs is None or any("failed" in row or "error" in row for row in prs))
    ready_unread = swept and not any("SPEC_READY (spawnable)" in row for row in ready_block or [])
    name, items = plan_of(lines)
    problems = problems_of(lines)

    # Nothing can be merged while the plans repository lacks the engine's files.
    push = next((p.split("\n")[1].strip() for p in problems
                 if "\n" in p and not p.startswith("[tests]") and "two_repo_gate.py push" in p
                 and "plans repository" in p.split("\n")[0]), "")
    if push:
        step = f"Next: put the engine's files on the plans repository. {push}"
    elif pr_rows:
        step = f"Next: {len(pr_rows)} open pull request(s) to review or merge."
    elif ready:
        step = f"Next: build the {ready} ready Discussion(s)."
    elif items:
        step = "Next: carry on with the plan below."
    elif pr_unread or ready_unread:
        step = "Next: GitHub could not be read, so open work is unknown. See the problems below."
    elif not swept:
        step = "Next: run without --no-sweeps to see open pull requests and ready Discussions."
    else:
        step = "No plan and nothing open: tell me what you want to build."

    out = [step, ""]
    out.append(f"Plan: {name}" if name else "Plan: none")
    out += some(items, 6)
    if not swept:
        out.append("Open pull requests and ready Discussions: not checked (--no-sweeps)")
    else:
        out.append("Open pull requests: " + ("not read" if pr_unread else str(len(pr_rows)) if pr_rows else "none"))
        out += some(pr_rows, 5)
        out.append("Ready Discussions: " + ("not read" if ready_unread else str(ready) if ready else "none"))
        out += some([row for row in ready_block or [] if "BLOCKED" in row], 2)
    unposted = [row for row in block(lines, "## Unposted Discussion text") or [] if "NOT POSTED" in row]
    if unposted:
        out.append("Discussion text nothing has posted:")
        out += some(unposted, 2)
    if problems:
        out.append("Problems:")
        out += some(problems, 8)
    else:
        out.append("Problems: none found")
    out += ["", f"Everything else, in full: {path}"]
    return "\n".join(out)


def without_impossible_usage(text):
    """A share of a limit above 100% is wrong whatever produced it: say so instead."""
    return re.sub(r"(?<![\d.])(?:10\d\.\d*[1-9]\d*|10[1-9](?:\.\d+)?|1[1-9]\d(?:\.\d+)?|[2-9]\d\d(?:\.\d+)?|\d{4,}(?:\.\d+)?)%",
                  "(not shown: the figure cannot be right)", text)


def main(argv):
    path, args = argv[1], argv[2:]
    with open(path, encoding="utf-8", errors="replace") as handle:
        text = handle.read()
    cleaned = without_impossible_usage(text)
    if cleaned != text:
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(cleaned)
    result = report(cleaned, path, args)
    if result is None:
        return 1
    print(result)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
