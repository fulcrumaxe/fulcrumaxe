---
name: feedback_read_ci_log_before_acting
description: "Read the CI log before acting on a CI result"
type: feedback
tier: transferable
---
Read the CI log before acting on a CI result: the error lines, and which step is running and for how long. Never cancel or rerun on the run status alone. A failed job's log can be read while the rest of the run is still going.

**Why:** A real guard failure was taken for a killed runner and rerun. A slow but healthy run was cancelled as hung. A failure went undiagnosed for three check-ins because the whole run had not finished.

**How to apply:** Grep the stripped log for the runner's error marker and read the lines above each hit down to the first real failure. Cancel only when output has stopped for more than 15 minutes. List the steps with their times before saying a run is stuck. Read a failed job's log through the jobs API before the run ends. A CI-fix brief runs every step of the failing job, because a failed early step skips later ones and hides their failures until the next push.
