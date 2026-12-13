---
name: feedback_stray_commondir
description: "Stray commondir files break every worktree agent"
type: feedback
tier: transferable
---
If every worktree-isolated agent fails with a git-config or not-a-git-repository error, look for a stray .git/commondir or .git/config.worktree in the main repo and move them out. Check for them after any build that runs inside a linked worktree.

**Why:** All worktree agents were down for about seven hours.

**How to apply:** Debug the harness with its debug log if the cause is something else.
