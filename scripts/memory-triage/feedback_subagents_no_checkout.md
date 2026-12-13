---
name: feedback_subagents_no_checkout
description: "Sub-agents work without checkout, switch or reset"
type: feedback
tier: transferable
---
Sub-agents work under the engine sandbox: no checkout, switch or reset. Every rebuild or other-repo brief gives a method that needs none of these. Scratch-tree git always uses git -C with an absolute path, chained with &&, never cd followed by git with a semicolon. Export a tree with an archive, never with --work-tree against the main repo. Never symlink dependency folders from the main checkout.

**Why:** Rebuild builders stopped on blocked git verbs. A failed cd ran add and commit in the main checkout. A --work-tree export overwrote the main index. A symlinked dependency folder made installs write into the main checkout.

**How to apply:** Rebuild with no overlap: write each file from the branch, then rebuild the commit. With overlap: merge main into the worktree, then apply the PR's own patch three-way. Another repo is cloned inside the agent's own worktree and pushed with HEAD:refs/heads/<branch>. Do not rely on set -e in the agent shell.
