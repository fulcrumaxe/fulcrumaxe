---
name: feedback_no_pause_for_incidents
description: "Do not pause for provider incidents"
type: feedback
tier: transferable
---
Do not pause work just because the code host or a provider has an open incident. Stop or retry only on a failure you actually see, and after any merge during an incident, verify the post-merge bookkeeping landed.

**Why:** A pre-emptive pause for an incident that never touched the team cost queue time.

**How to apply:** Gates already fail closed on bad reads.
