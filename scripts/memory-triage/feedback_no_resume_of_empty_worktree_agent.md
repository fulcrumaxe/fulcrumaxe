---
name: feedback_no_resume_of_empty_worktree_agent
description: "Do not resume a worktree agent that stopped without changes"
type: feedback
tier: transferable
---
Do not resume, by message, a worktree agent that stopped without changing any files: its worktree has already been removed. Spawn a fresh agent with the full brief plus the ruling appended.

**Why:** A resumed agent woke in the main checkout and correctly refused to work, wasting a round each time.

**How to apply:** A builder that stops to ask a question before writing code counts as a no-change stop. Post the ruling first, then respawn. Use messages only for running agents, or agents that have work on disk.
