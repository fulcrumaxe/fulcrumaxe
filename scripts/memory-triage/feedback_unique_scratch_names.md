---
name: feedback_unique_scratch_names
description: "Use unique scratch names; parallel agents share one folder"
type: feedback
tier: transferable
---
Parallel agents share one scratch folder. Every task uses a unique prefix or subfolder and never runs a scratch script it did not write. A file that will be posted somewhere is given a unique name, re-read right before posting, and read back from the destination afterwards.

**Why:** One agent ran another's mutation script against the other's worktree. A Spec correction was overwritten seconds before posting, and the wrong text went out.

**How to apply:** Put scratch/<pr>-<role>/ naming in every brief.
