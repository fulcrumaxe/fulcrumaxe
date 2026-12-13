---
name: feedback_one_agent_per_pr_branch
description: "One agent per PR branch"
type: feedback
tier: transferable
---
One agent per PR branch. Before spawning a replacement, confirm the original has stopped. A resuming or queued reply to a message means the original agent now owns the follow-up.

**Why:** Two writers force-pushed over each other for hours, and replacements opened duplicate PRs.

**How to apply:** Check the running-agent list first. If two agents do end up on one branch, stop one at once and have the survivor take the other's tree. After messaging an agent, wait for its next notification, or stop it, before spawning a replacement.
