---
name: feedback_automate_owner_setup
description: "Script owner setup before handing over a checklist"
type: feedback
tier: transferable
---
Script any setup that does not need the owner's own accounts (generated secrets, derived URLs, provider manifests) before you hand over a checklist. Hand owner-run steps over as one ready script, dry-run by default, with a short command to run it, never a long pasted one-liner. Permission and settings changes go to the owner as a script; the agent never edits them itself.

**Why:** The owner hand-pasted about 25 values, several of which a script could have written, and some were pasted wrong. Settings edits by the Team Lead are refused as self-modification. Allow rules placed in project or local settings were silently ignored by the harness.

**How to apply:** Checklists keep one short block per item: what it is, how to make it, where it goes. Classifier allow rules belong in user-level settings.
