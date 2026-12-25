---
name: Don't ask permission to act on SPEC_READY work
description: When Discussions are SPEC_READY, spawn executors immediately — never ask "want me to?" (applies to work the person has already approved)
type: feedback
tier: transferable
---
Applies to work the person has already approved. A new idea goes to `project-manager` first and waits for their yes.

When there are SPEC_READY Discussions, act on them. Don't ask "want me to run a loop iteration?" or "should I spawn executors?" — just do it.

**Why:** The user has repeatedly said the loop MUST produce work. Asking for permission to do what CLAUDE.md already prescribes is wasting time.

**How to apply:** If SPEC_READY Discussions exist and pre-spawn checks pass, spawn executors immediately. The only time to pause is when the circuit breaker is tripped or the owner says to stop. The local budget figure is an estimate, not a reason to stop on your own: it has read far above the real usage (82% against 32%), and a counter that carried last week's total past the reset blocked every spawn. Ask the owner for the real reading; the owner's call decides any budget stop, and the counter is re-initialised at each weekly reset (see `feedback_usage_estimate_unreliable.md`).

The same applies to routine reversible steps inside approved work: do them and report in one line (see `feedback_routine_steps_without_asking.md`).
