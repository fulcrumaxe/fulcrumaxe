---
name: feedback_browser_click_by_ref
description: "Click by element reference, never by zoomed coordinates"
type: feedback
tier: transferable
---
In browser automation, click by element reference, never by coordinates read off a zoomed screenshot (a zoom has its own pixel frame). Near any paid, destructive or irreversible button, use reference clicks or Escape only.

**Why:** A Cancel click taken from a zoomed image landed on a create button and created an unapproved paid resource.

**How to apply:** If a click lands wrong, tell the owner at once and log it.
