"""Put the interview's dial answers into the registry the spawn check reads.

Answers can only lower a level. Raising one is done on the dashboard.
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))


def in_use(check, dial: str) -> int:
    """The highest level the spawn check allows: what is really in force."""
    return next((level for level in range(5, 0, -1) if check(dial, level)[0]), 0)


def offered(question_to_dial: dict) -> dict:
    """{question id: the level to offer}: what the spawn check uses now.

    While a dial is raised for a time only, the normal level is offered and that
    is said on stderr.
    """
    try:
        from fx_engine.dial_registry import check, list_directives, temporary

        state = {entry["class"]: entry for entry in list_directives()}
        levels = {}
        for question, dial in question_to_dial.items():
            used = in_use(check, dial)
            raised = temporary(state[dial])
            if raised and raised[0] < used:
                print(f"  {dial} is at {used} only until {raised[1]} at the latest; its normal level "
                      f"{raised[0]} is offered. Leaving it changes nothing: the raise ends by itself.",
                      file=sys.stderr)
                used = raised[0]
            levels[question] = str(used)
        return levels
    except Exception:  # noqa: BLE001 - offer nothing rather than a guess
        return {}


def in_force(dials) -> dict:
    """{dial: the level in use}; empty when it cannot be read."""
    try:
        from fx_engine.dial_registry import check

        return {dial: in_use(check, dial) for dial in dials}
    except Exception:  # noqa: BLE001 - apply() says what is wrong
        return {}


def apply(answers: dict, asked: list) -> None:
    """Lower the dials to *answers* ({dial: level}); show the levels of *asked*.

    A question answered with the offered level is not in *answers*. A failure is
    said, never passed over: the person must not think the lower level applies.
    """
    try:
        from fx_engine.dial_registry import check, list_directives, lower_dial_from_interview, temporary

        state = {entry["class"]: entry for entry in list_directives()}
        stays = []
        for dial, level in answers.items():
            if level > state[dial]["level"]:
                stays.append(f"{dial} {in_use(check, dial)} (you answered {level})")
            elif level < state[dial]["level"]:
                try:
                    lower_dial_from_interview(dial, level)
                except Exception as exc:  # noqa: BLE001
                    now = in_use(check, dial)
                    if now <= level:
                        print(f"ERROR: {dial} is now at {now}, but the change could not be written to "
                              f"the audit log ({exc}).", file=sys.stderr)
                    else:
                        print(f"ERROR: {dial} was NOT lowered to {level} ({exc}). Lower it on the "
                              "dashboard.", file=sys.stderr)
        if stays:
            print(f"The level in use stays: {', '.join(stays)}. A level is raised on the dashboard, "
                  "or see \"Changing a dial yourself\" in the engine's README.")
        print("Dial levels the spawn check uses: "
              + ", ".join(f"{dial} {in_use(check, dial)}" for dial in asked))
        for entry in list_directives():
            raised = temporary(entry) if entry["class"] in asked else None
            if raised:
                print(f"{entry['class']} is at {entry['level']} only until {raised[1]} at the latest; "
                      f"then {raised[0]}.")
    except Exception as exc:  # noqa: BLE001
        print(f"ERROR: your dial answers are NOT in force ({exc}). The spawn check may allow "
              "more than you chose: lower the dials on the dashboard.", file=sys.stderr)
