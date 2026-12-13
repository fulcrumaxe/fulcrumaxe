---
name: feedback_no_pattern_kills
description: "Never kill or wait by command-line pattern"
type: feedback
tier: transferable
---
Never use pgrep, pkill or grep-then-kill with a pattern that also appears in your own command line. Find processes by exact argv fields or by pid files, and serialise jobs with flock, not with pgrep wait loops. Killing a wrapper does not kill its children: kill the whole process tree. Never edit a script in place while it is running; run a frozen copy.

**Why:** Wait loops matched each other's command lines and deadlocked for hours. Pattern kills killed the caller's own shell, so relaunches silently never ran. A script edited while running died with a syntax error.

**How to apply:** Write the pid to a file when you start something, and kill that pid. Use one lock file per resource. To check liveness, inspect child processes or log files, not pgrep -f.
