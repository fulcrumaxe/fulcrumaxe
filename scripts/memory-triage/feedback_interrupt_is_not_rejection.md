---
name: feedback_interrupt_is_not_rejection
description: "An interrupted tool call is not a rejection"
type: feedback
tier: transferable
---
A tool call cut short because the owner started typing is an interrupt, not a rejection. Answer their message, then re-issue the cancelled calls unless they said to stop.

**Why:** Two interrupted spawns were read as no, and all new work was held for an hour.

**How to apply:** Pause only on explicit words such as stop, hold or don't.
