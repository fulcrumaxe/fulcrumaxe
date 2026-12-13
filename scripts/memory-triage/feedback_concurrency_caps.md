---
name: concurrency-caps
description: "Team Lead concurrency caps — defaults of 4 executors and 4 others, scaled to the machine; at most ~2 heavy suites at once"
metadata: 
  node_type: memory
  type: feedback
tier: transferable
---

**Default concurrency caps for Team Lead spawning (scale them to the machine; a small host may need fewer):**

- **Max 4 executors** in flight at any time (executors hold worktrees, run preflight, hit state.db hardest)
- **Max 4 other agents** (reviewers, PMs, panel specialists, debaters, etc.) in flight at any time
- **= 8 total** ceiling

User clarified the cap on 2026-05-14: "no more than 4 executors and 4 other agents at any given time."

**Why:**
- Set 2026-05-14 after an aggressive parallel batch (7 executors + 4 impl-coords + 10 panel specialists ≈ 21 concurrent agents) caused systemic stall:
  - 11 processes deadlocked on `state.db` SQLite locks
  - 29 hung `preflight.sh` instances accumulated
  - GraphQL rate limit (5000/hr) exhausted
  - Multiple zombie shells in `team_status` / `stuck-pr-detect` recovery loops
- Updates [[feedback_higher_agent_concurrency]] which said "4-6+ parallel subagents" — that was the floor for "we're not parallelizing enough"; THIS rule is the ceiling for "we've overwhelmed the box."

**How to apply:**
- Before spawning, count active executors + active others. If at cap, queue the spawn — don't fire.
- Panel specialists are cheap (Haiku, ≤30K tokens, ≤60s each) but still count toward total — fire them in waves of 5, not 5×N panels in parallel.
- Code-reviewers + security-reviewers also count — when 4 executors are running, hold reviews until at least 2 executors finish.
- The cap applies even when subscription quota has headroom. The bottleneck is local concurrency (state.db, GH API, preflight) and machine memory, not Anthropic spend.
- The caps are machine-relative. On a 12-core, 15 GB host about 6 live agents in total (3 to 4 builders) was the most it could take. Budget memory and heavy test suites, not just the agent count: run at most about 2 full suites at once, under one shared lock (see `feedback_one_heavy_suite_at_a_time.md`). Parallelise agents, not heavy suites.

**Exception:** A single hot-path hotfix (e.g. spawn-gate broken) overrides the cap — that's an emergency, the rest of the pipeline doesn't matter until it's fixed.
