---
name: feedback_estimate_from_measured_rate
description: "Give estimates from measured throughput"
type: feedback
tier: transferable
---
Give time estimates from measured throughput, not padded guesses. Count what merged since the work started, divide by elapsed time, and project from that. The serial dependency chain sets the floor.

**Why:** Saying "days" when the measured rate said "hours" made the owner plan around wrong numbers.

**How to apply:** Before any ETA, count today's merged and open items. Give a range (6 h at the current rate, 12 h if reviews double). Recalculate every time you are asked; never repeat an old figure.
