---
name: feedback_verify_state_before_claiming
description: "Check the real state before claiming progress"
type: feedback
tier: transferable
---
Before you claim progress or list what is left, check the real state: what is on main, what the live environment has, and which planned rows map to merged PRs. Say whether each answer is verified or from notes.

**Why:** Plan files record what was planned, not what merged. Answers built from notes claimed work that was never built, listed finished setup as outstanding, and gave stale counts.

**How to apply:** Map every child row to a merged PR; anything unmapped counts as not started. A roadmap edit also refreshes row statuses against merged PRs, and a row is marked done only with a merged PR number. Read the live environment's settings, including environment-level secrets, before calling an owner step missing. Fetch the current upstream rather than trusting a local checkout that may be stale.
