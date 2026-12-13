---
name: feedback_wip_limit_open_prs
description: "Keep a work-in-progress limit on open PRs"
type: feedback
tier: transferable
---
Keep a work-in-progress limit on open PRs, and size the number of builders to review and merge capacity, not to budget. Finish open PRs (fixes, rebases, reviews, merges) before starting new rows. When reviewed PRs pile up behind the merge queue, stop starting new rows. Keep every slot busy, but within the cap.

**Why:** A burst of builders with no limit left about 25 open PRs, which then cost hours of rebases, stale merge refs and conflicts. Calling older open PRs leftovers let red, half-done work rot.

**How to apply:** Count open PRs before every new-row spawn. At the cap, a free slot goes to fix rounds, rebases, rechecks or the merge drain. Track open-PR count and oldest-PR age. Close a PR only with proof that main already has the change.
