---
name: feedback_stale_merge_ref_check
description: "Check which main a CI run actually merged"
type: feedback
tier: transferable
---
Re-running an old CI run reuses its original merge commit, and closing and reopening a PR often does not refresh the merge ref. A base retarget emits only an edited event, which most PR triggers ignore. Check the Merge X into Y line in the CI log; if Y is not the current main, push a fresh commit to force a new merge ref.

**Why:** Reruns and retriggers tested an old main again and again: hours of reruns, a gate passing on a stale base, and stacked PRs sitting with zero CI runs.

**How to apply:** When choosing a run, skip cancelled duplicates. Close and reopen only when the head has no check runs at all.
