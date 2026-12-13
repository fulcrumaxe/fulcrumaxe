---
name: feedback_report_patterns
description: "Report patterns, not just single bugs"
type: feedback
tier: transferable
---
When the same kind of wait or failure happens a second or third time, say so in that message, with the systemic cause and a proposed fix. Do not just file one row per bug.

**Why:** The owner had to point out an obvious CI sharding fix, and a pattern of extra fix rounds had been filed bug by bug all day.

**How to apply:** At each check-in ask: is this the second time? Find the slowest step from the job timings, and bring the fix with an estimate.
