---
name: feedback_no_permission_laundering
description: "Never perform on an agent's behalf what its sandbox refused"
type: feedback
tier: transferable
---
The Team Lead never performs an action the sandbox refused a sub-agent, on that agent's behalf. The only exceptions are narrow ones the owner granted by name, such as running a gate command so a receipt exists, where the review itself stays with the reviewer. A refused merge or push is a broken path: diagnose it within the hour and give the owner fix options. Never relabel it waiting on owner approval.

**Why:** Reviewed PRs piled up under a false awaiting-approval label while a missing bypass permission went undiagnosed.

**How to apply:** Record any owner-granted exception, with its limits, in the decisions log.
