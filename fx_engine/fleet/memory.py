"""Refuse to start an agent when the computer is short of memory.

``pre-spawn-check.sh`` runs ``python3 -m fx_engine.fleet.memory`` before a spawn. It reads
MemAvailable (what a new process can get without swapping; MemFree is much lower on a normal
computer) and compares it with ``min_free_memory_mb`` in the fleet ``config.json``, the same file
that holds ``fleet_cap``. Default 2048; 0 switches the check off.

Where the figure cannot be read (macOS, a container without /proc) the spawn goes ahead and one
line says so: a check that cannot run must not stop all work.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Optional, Tuple

from fx_engine.fleet.concurrency import FLEET_CONFIG_PATH

DEFAULT_MIN_FREE_MB = 2048
MEMINFO = Path("/proc/meminfo")


def available_mb(meminfo: Path = MEMINFO) -> Optional[int]:
    """MemAvailable in MB, or None when it cannot be read."""
    try:
        for line in meminfo.read_text().splitlines():
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) // 1024
    except (OSError, ValueError, IndexError):
        pass
    return None


def limit_mb(config: Path) -> Tuple[int, str]:
    """(limit in MB, note about a setting that could not be used)."""
    try:
        data = json.loads(config.read_text())
    except FileNotFoundError:
        return DEFAULT_MIN_FREE_MB, ""
    except (OSError, ValueError):
        return DEFAULT_MIN_FREE_MB, f"cannot read {config}; using {DEFAULT_MIN_FREE_MB} MB"
    value = data.get("min_free_memory_mb") if isinstance(data, dict) else None
    if value is None:
        return DEFAULT_MIN_FREE_MB, ""
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return value, ""
    return DEFAULT_MIN_FREE_MB, (
        f"min_free_memory_mb in {config} is not a whole number of MB; using {DEFAULT_MIN_FREE_MB}")


def check(meminfo: Path = MEMINFO, config: Path = FLEET_CONFIG_PATH) -> Tuple[bool, str]:
    """(may start, one line to show; empty when there is nothing to say)."""
    limit, note = limit_mb(config)
    prefix = f"NOTE: {note}. " if note else ""
    if limit == 0:
        return True, prefix.strip()
    free = available_mb(meminfo)
    if free is None:
        return True, f"{prefix}NOTE: available memory cannot be read here; starting without the check."
    if free < limit:
        return False, (
            f"{prefix}ERROR: blocked_reason=low_memory — {free} MB of memory available, {limit} MB "
            f"needed to start an agent. Wait for a running agent to finish, or change "
            f"min_free_memory_mb in {config} (0 switches the check off).")
    return True, prefix.strip()


def main() -> int:
    ok, line = check()
    if line:
        print(line, file=sys.stderr)
    return 0 if ok else 3


if __name__ == "__main__":
    sys.exit(main())
