---
name: Keep every agent slot busy, within a cap on open PRs
description: Run several worktree-isolated agents at once, but keep a limit on open PRs; fix rounds, rebases and merges come before new rows
type: feedback
tier: transferable
---
When the owner is watching and wants more throughput, fill the agent slots with ready work in parallel (worktree-isolated executors, plus project-manager seats for DISCUSSING items). Do not serialise one-per-iteration. But "full speed" means every slot busy within a limit on open PRs, not an unbounded burst.

**Why:** An earlier version of this lesson said to spawn all ready work at once and resolve conflicts at merge time. With no limit on open PRs, a burst of builders left about 25 open PRs, and the rebases, stale merge refs and conflicts cost more than the burst built. Throughput rose once a cap on open PRs was enforced and was raised only as the merge queue got faster.

**How to apply:**
- Before each new-row spawn, count open PRs. Below the cap, spawn ready work in parallel (use `isolation: "worktree"` whenever two agents may touch the same file).
- At the cap, a free slot goes to fix rounds, rebases, rechecks or the merge drain first; new rows wait.
- Finish open PRs before starting new rows. Size builders to review and merge capacity, not to budget.
- See `feedback_wip_limit_open_prs.md` for the rule and `feedback_concurrency_caps.md` for the per-machine agent caps.
