---
name: feedback_one_heavy_suite_at_a_time
description: "Run one heavy test suite at a time per shared machine"
type: feedback
tier: transferable
---
Run at most about two full test suites at once on a shared machine, under one shared lock. Budget memory and heavy suites, not just the number of agents. Never make agents generate artificial load; in deflake work, simulate slowness inside the test. Do not put load-average sleep gates in briefs; wait on the specific competing job's lock instead.

**Why:** Parallel full suites pushed the host into swap and out-of-memory kills. The OOM killer took the credential keyring and all code-host access was down for hours, repeatedly. Timing tests failed with no code cause.

**How to apply:** Take the lock per test run, not around a whole sweep, and put timeout --kill-after inside the lock. Start no new agent while free memory is low. Check load and memory before blaming a PR for a timing failure. If the code host suddenly says unauthenticated, check the kernel OOM log first. When memory or swap looks wrong, count leaked test-database processes first; test harnesses must stop their database on signal and reap stale ones at start.
