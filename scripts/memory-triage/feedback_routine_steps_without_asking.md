---
name: feedback_routine_steps_without_asking
description: "Routine reversible steps inside approved work need no permission"
type: feedback
tier: transferable
---
Routine, reversible steps inside work that is already approved are done without asking, then reported in one line. Once the owner approves a kind of step, that approval stands for the same kind next time.

**Why:** Asking before reruns, restarts, rebuilds and test steps stalled the pipeline for hours.

**How to apply:** Do without asking: re-trigger CI, rebuild a PR on a moved main, restart a watcher or lane that was stopped, run steps of a pre-approved test plan. Still ask for: settings and permissions, credentials, spending money, deletes, anything public or irreversible. When listing risks, name only the ones you genuinely cannot act on yourself.
