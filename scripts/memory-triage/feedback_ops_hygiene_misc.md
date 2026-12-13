---
name: feedback_ops_hygiene_misc
description: "Small operating rules: local clock, no git in guarded workspaces, workflow opt-in, role fit"
type: feedback
tier: transferable
---
Use the owner's local clock for today and tonight, and never defer work to tomorrow while budget and hours remain. Never run git or any other writing tool inside a workspace that a guard is snapshotting: even read-looking git commands rewrite the index. Changes to CI workflow files need the owner's explicit opt-in for each change. Before spawning a role, check that its tools and repo scope fit the task.

**Why:** A UTC evening was called end of day with eight owner hours left. A git status threw away a passing 16-minute check. Workflow edits are high-blast-radius. Spawns with the wrong role came back blocked after reading nothing.

**How to apply:** These are small, independent rules grouped together; split them into separate seeds if any needs more room.
