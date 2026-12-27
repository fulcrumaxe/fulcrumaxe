"""Name a test that hangs, show what it is waiting for, fail it and go on.

Load with `-p scripts.lib.pytest_hang_report` from the repository root. After
FX_HANG_AFTER seconds (default 300) on one test it writes to the run's stderr:
the test, the processes started since the test began with their command lines,
and the Python stacks. Then it kills those processes and fails the test, so the
rest of the suite still runs. Linux only for the process list.

The log may be public: environment values and NAME=value words are masked.
"""

import faulthandler
import os
import re
import signal
import threading
import time

import pytest

from hooks.log_redaction import redact

# Imported before pytest starts capturing, so this is the real stderr.
_OUT = os.dup(2)
_LIMIT = float(os.environ.get("FX_HANG_AFTER", "300"))
_running = None
_hung = set()


def _stat(pid):
    """(state, ppid, pgrp, starttime) of a process, or None once it is gone."""
    try:
        with open(f"/proc/{pid}/stat") as fh:
            fields = fh.read().rsplit(")", 1)[1].split()
    except (OSError, IndexError):
        return None
    # state, ppid, pgrp, ... starttime is the 20th field after the name
    return fields[0], int(fields[1]), int(fields[2]), int(fields[19])


def _say(text):
    os.write(_OUT, (text + "\n").encode("utf-8", "replace"))


def _mask(text):
    text = redact(text)
    for value in sorted({v for v in os.environ.values() if len(v) >= 6}, key=len, reverse=True):
        text = text.replace(value, "***")
    text = re.sub(r"([A-Za-z_][A-Za-z0-9_-]*=)[^\s'\";]+", r"\1***", text)
    text = re.sub(r"(?i)\b(bearer|basic|token)\s+[^\s'\"]+", r"\1 ***", text)
    return re.sub(r"(://)[^/@\s]+@", r"\1***@", text)


def _started_since(ticks):
    """(pid, starttime, command line) of this run's processes started at or after
    `ticks`: our descendants, and orphans left in our process group."""
    names = os.listdir("/proc") if os.path.isdir("/proc") else []
    table = {int(n): s for n in names if n.isdigit() and (s := _stat(n))}
    me, group = os.getpid(), os.getpgrp()
    found = []
    for pid, (state, ppid, pgrp, started) in table.items():
        parent, seen = ppid, set()
        while parent in table and parent != me and parent not in seen:
            seen.add(parent)
            parent = table[parent][1]
        ours = parent == me or (ppid == 1 and pgrp == group)
        if pid != me and ours and started >= ticks and state != "Z":
            try:
                with open(f"/proc/{pid}/cmdline", "rb") as fh:
                    words = fh.read().decode("utf-8", "replace").split("\0")
            except OSError:
                continue
            found.append((pid, started, _mask(" ".join(w for w in words if w))[:400]))
    return found


def _report(nodeid, ticks, main_thread):
    _say(f"\n=== HANG: {nodeid} has run for {_LIMIT:g}s ===")
    _hung.add(nodeid)
    children = _started_since(ticks)
    for pid, _, command in children:
        _say(f"child {pid}: {command}")
    if not children:
        _say("no child process: it waits inside Python")
    faulthandler.dump_traceback(file=_OUT, all_threads=True)
    for pid, started, _ in children:
        # the stacks took a moment: kill only if the number still means that process
        if (_stat(pid) or (None,) * 4)[3] != started:
            continue
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    if _running == nodeid:
        signal.pthread_kill(main_thread, signal.SIGUSR2)


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_makereport(item, call):
    report = (yield).get_result()
    # a test that swallows the failure signal still does not pass
    if item.nodeid in _hung and report.passed and report.when == "call":
        report.outcome, report.longrepr = "failed", f"hung for {_LIMIT:g}s, see the HANG report above"


@pytest.hookimpl(hookwrapper=True)
def pytest_runtest_protocol(item, nextitem):
    global _running

    def fail(signum, frame):
        if _running == item.nodeid:
            pytest.fail(f"hung for {_LIMIT:g}s, see the HANG report above", pytrace=True)

    previous = signal.signal(signal.SIGUSR2, fail)
    _running = item.nodeid
    ticks = 0
    if hasattr(time, "CLOCK_BOOTTIME"):
        ticks = int(time.clock_gettime(time.CLOCK_BOOTTIME) * os.sysconf("SC_CLK_TCK")) - 1
    timer = threading.Timer(_LIMIT, _report, (item.nodeid, ticks, threading.get_ident()))
    timer.daemon = True
    timer.start()
    try:
        yield
    finally:
        _running = None
        timer.cancel()
        timer.join(10)
        signal.signal(signal.SIGUSR2, previous)
