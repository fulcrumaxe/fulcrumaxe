---
name: feedback_coverage_not_count
description: "A validation gate proves what it covered, not how many runs passed"
type: feedback
tier: transferable
---
When a gate asks for evidence that something works, list which kinds of work each run exercised before you claim it works. Ten runs of the same kind prove one thing.

**Why:** A pass count looked convincing while whole paths had never run once.

**How to apply:** Keep a short table of run against capability. Pick the next run for the gap most likely to hold a bug, and say which paths are still unproven.
