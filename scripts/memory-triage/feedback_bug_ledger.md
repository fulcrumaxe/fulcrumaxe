---
name: feedback_bug_ledger
description: "Keep a ledger for bugs found in live testing"
type: feedback
tier: transferable
---
Every bug found in live or end-to-end testing gets a ledger row the moment it is found: id, description, date, component, whether it blocks launch, fix PRs, and status (fixed only once the fix PR has merged). Keep a verification ledger with one row per merged PR, and deploy to staging before testing if anything has merged since the last deploy.

**Why:** Asked how many of a few dozen bugs were fixed, there was no count. Testing against a stale staging deploy cost two counted runs.

**How to apply:** Quote counts only from the ledger.
