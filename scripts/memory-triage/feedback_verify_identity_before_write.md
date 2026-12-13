---
name: feedback_verify_identity_before_write
description: "Verify the code-host identity before any write"
type: feedback
tier: transferable
---
Verify the active code-host identity before any write, and after any admin step run under another account. Use a secondary account per command through a token, never by switching the global active account. Never print tokens.

**Why:** For 90 minutes, agent reviews and labels went out under the owner's admin identity, which some gates trust as the boss.

**How to apply:** Check the identity at every check-in and before merge waiters start.
