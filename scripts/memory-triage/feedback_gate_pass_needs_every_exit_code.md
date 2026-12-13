---
name: feedback_gate_pass_needs_every_exit_code
description: "A gate result file existing is not a pass"
type: feedback
tier: transferable
---
A gate result file existing is not a pass: check every recorded exit code. A pipeline's exit status is its last command's, so never post a status after a pipe into tail. Never kill a running gate; it rewrites the result for that head. Read a deploy's exit code and ready state before calling it done.

**Why:** Merges happened with PASS written over failing check runs. A success status was posted on a refused gate. Killing a duplicate run destroyed a real PASS. A failed deploy was reported as done.

**How to apply:** Lane scripts require every exit code to be 0, no timeout and not partial before they write PASS. Use pipefail. If a PASS already exists for the head, use it instead of starting a second run.
