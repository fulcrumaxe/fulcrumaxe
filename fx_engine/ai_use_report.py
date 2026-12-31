#!/usr/bin/env python3
"""Estimated AI use of one Discussion, from the agents' measured runs.

    python3 fx_engine/ai_use_report.py --discussion 42          # a comment body
    python3 fx_engine/ai_use_report.py --discussion 42 --total  # one number

Priced by ai_use_price.py. An agent that was not measured, or used a model with
no list price, is "not measured" and never counted as nothing. The comment is
empty when no agent is measured; the total is empty unless every agent is.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

_ENGINE_ROOT = str(Path(__file__).resolve().parent.parent)
if _ENGINE_ROOT not in sys.path:
    sys.path.insert(0, _ENGINE_ROOT)

from fx_engine import ai_use_price  # noqa: E402


def estimates(conn, discussion: int) -> list[tuple[str, float | None]]:
    """(role, dollars or None when not measured) for each agent of *discussion*."""
    rows = conn.execute("SELECT role, model_usage FROM agent_run WHERE discussion = ?",
                        [discussion]).fetchall()
    found = []
    for role, usage in rows:
        models = json.loads(usage) if usage else {}
        dollars, unpriced = ai_use_price.estimate(models)
        found.append((role or "unknown", dollars if models and not unpriced else None))
    return found


def total(found: list[tuple[str, float | None]]) -> float | None:
    """The sum, only when nothing is missing from it."""
    if not found or any(dollars is None for _, dollars in found):
        return None
    return sum(dollars for _, dollars in found)


def _money(values: list[float | None]) -> str:
    measured = [v for v in values if v is not None]
    return f"${sum(measured):.2f}" if measured else "not measured"


def comment(found: list[tuple[str, float | None]], discussion: int) -> str:
    if all(dollars is None for _, dollars in found):
        return ""
    roles: dict[str, list[float | None]] = {}
    for role, dollars in found:
        roles.setdefault(role, []).append(dollars)
    lines = [f"**Discussion #{discussion}: {ai_use_price.WORDING}**", "",
             "| Role | Agents | Estimate (USD, list prices) |", "|------|-------:|---------:|"]
    lines += [f"| {role} | {len(values)} | {_money(values)} |"
              for role, values in sorted(roles.items())]
    lines.append(f"| **Total** | {len(found)} | **{_money([d for _, d in found])}** |")
    missing = sum(dollars is None for _, dollars in found)
    if missing:
        lines += ["", f"{missing} of {len(found)} agents not measured and not in these sums."]
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--discussion", type=int, required=True)
    parser.add_argument("--total", action="store_true")
    args = parser.parse_args(argv)
    try:
        from fx_engine.stats_connection import get_read_connection  # noqa: PLC0415

        conn = get_read_connection()
        try:
            found = estimates(conn, args.discussion)
        finally:
            conn.close()
    except Exception as exc:  # noqa: BLE001 - said in a sentence, not a traceback
        print(f"estimated AI use: not measured ({type(exc).__name__}: {exc})", file=sys.stderr)
        return 3
    if args.total:
        value = total(found)
        said = "" if value is None else f"{value:.4f}"
    else:
        said = comment(found, args.discussion)
    if said:
        print(said)
    return 0


if __name__ == "__main__":
    sys.exit(main())
