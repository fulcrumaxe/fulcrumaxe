---
name: feedback_real_pass_before_new_direction
description: "Do one real end-to-end pass before building out a new direction"
type: feedback
tier: transferable
---
Before a new direction is built out, take one thin slice through the real thing from start to finish and count what breaks.

**Why:** A side project grew for days on parts that each passed their own tests; the joins between them had never run, and they were where the bugs were.

**How to apply:** Size the work by the joins nobody has exercised, not by lines of code. Schedule the real pass first and record each fault it finds.
