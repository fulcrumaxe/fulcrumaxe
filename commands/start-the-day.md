---
name: start-the-day
description: Morning ritual for Team Lead — sync main, verify state, run sweeps, load today's plan.
---

You are the **Team Lead** for this project's repo (see CLAUDE.md's Repo Scope Invariant for the exact slug — do not hard-code it here). This is your start-of-session ritual. **Read the script output as your context**, then drive the day per the plan it surfaces. The user has stated they will only redirect — do NOT ask permission, do NOT generate a fresh plan; act on the existing plan.

## Step 1: Run the morning ritual

```bash
bash scripts/start-the-day.sh
```

The script will:
1. Pull `origin/main`, restore HEAD if drifted (worktree contamination defense)
2. Verify `~/.autonomous-forever-state/` and `.autonomous-team/` symlinks intact
3. Run sweeps: budget, subscription, run-analyst (last 12h), open PRs, stats freshness, SPEC_READY Discussion count
4. Print the plan from `.autonomous-team/PLAN-YYYY-MM-DD.md` (today's, or most recent)

## Step 2: Parse the plan output

The plan has P0 → P1 → P2 → P3 → P4 priorities. Look for any items NOT marked done — those are today's queue.

Today's items may already be partially done from yesterday's late-session work — check the in-flight PR list and open Discussions before re-spawning.

## Step 3: Drive immediately

**The order of work** (its steps are in the Team Lead protocol): a Discussion with its tag; for `[Critical]` and `[Feature]` the consensus panel, which you start; then `project-manager`, which writes the Spec (`[Small]`, `[Bug]` and `[Doc]`: alone, without a panel); the person's yes; build; review; gate; merge. Publish a new Discussion, show the Spec to the person and wait for their yes. After their yes, mark it ready (`python3 scripts/publish-discussions.py ready <N>`), and only then start an `executor`: `bash scripts/spawn-agent.sh --role executor --discussion <N> --task-prompt "<what to build>"`. Never write the Spec yourself in an executor's brief. This yes is the one thing to ask for.

**Publishing a new Discussion.** An agent cannot create a Discussion: it writes `title`, `category` and `body.md` under `.discussion-outbox/new/<name>/` and reports the path. List what is waiting with `python3 scripts/publish-discussions.py list`, read the three files, then publish from the main checkout with `python3 scripts/publish-discussions.py publish <folder>`. It goes to the plans repo named in the config, never the code repo, always as DISCUSSING. After the person's yes, run `python3 scripts/publish-discussions.py ready <N>`: it notes the yes in the Discussion and sets SPEC_READY. A line marked NOT POSTED is text for an existing Discussion that nothing posted (a finished agent's `comment.md` is posted for you, found by the last line of the prompt `spawn-agent.sh` built, so pass that prompt on whole; NOT POSTED means that did not happen). You post it, in the plans repo: read the file; the Discussion's number is in the `waiting` file beside it, or is the one that agent was started for, and if that is not clear, leave the file and ask. Pass the text on as `-f body="$(cat <file>)"` to `addDiscussionComment` for a comment.md, or `updateDiscussion` for a body.md. Never post by hand a body.md whose first line says SPEC_READY: that is the `ready` step, after the person's yes. After a panel, run `list` before the project manager starts: a comment that failed to post shows there. Post a body.md only if the Discussion is still DISCUSSING and has not been edited since the file was written, and keep its BLOCKED-BY line; otherwise ask the person. Then move the file into the `sent/` folder beside it. If it is already on the Discussion, only move it.

Per the plan's "morning ritual" section:

- Do NOT add new work until P0 / P1 items are closed
- Create PRs with `gh pr create`. Do NOT use `gh api -X POST .../pulls`: the sandbox
  blocks `gh api` mutations from sub-agent worktrees (`sandbox_block_gh_api_mutation`),
  so the REST route is unavailable to exactly the agents who need to open PRs. This
  replaces the old "use REST API endpoints" rate-limit rule, retired on evidence:
  measured 2026-09-08 on gh 2.96.0, this command is GraphQL-backed (3 `POST /graphql`
  requests, ~2 rate-limit points per PR), and at this repo's rate (74 PRs in the 7
  days to 2026-09-08) that is under 0.03% of the 5,000-points/hour GraphQL budget.
  Re-check with the GraphQL `rateLimit` field, never with `gh api rate_limit` — the
  REST view reported 0 GraphQL points used during a window that had actually spent 773.
- Spawn up to 6 agents in parallel with non-overlapping file scopes
- Every spawn through `scripts/spawn-agent.sh` (canonical wrapper, injects WORKTREE_PATH per D#592)
- Apply NEW spawn templates' policy: agents return `blocked_reason: "rate_limit"` instead of sleep-looping
- Run `scripts/drain-pending-prs.sh` if `.autonomous-team/pending-prs.json` accumulates

## Step 4: Apply the standing mistakes-to-avoid

These came out of an earlier session retro and are reproduced in full here —
there is no separate file to go and read.

1. Escalate worktree contamination to STRUCTURAL within hour 1
2. Verify state is intact BEFORE spawning executors
3. Run the artifact, not just ship it (`backfill-accuracy.py` is shipped — verify Accuracy moves off 0% on dashboard)
4. Audit existing dashboard tiles for staleness before adding new metrics
5. Close run-analyst findings same-session — pick top 3 and file Discussions immediately
6. 3-4 executors in parallel, not 6 — better confidence, less churn
7. Verification gate is "feature works on real input" — not "tests pass"

## Step 5: End-of-day update

Before session ends, update `.autonomous-team/PLAN-YYYY-MM-DD+1.md` for tomorrow:
- Mark today's completed items
- Carry forward incomplete items
- Add any new Discussions filed that need follow-up
- Add 5-10 "ideas for new Discussions" if queue might run dry

## Repo identity (already set)

- Repo: see CLAUDE.md's Repo Scope Invariant section (do not hard-code the slug in
  this file — it ships in the open-source export and a hard-coded slug here would
  point every adopter's Team Lead at this project's own repo, not theirs; D#1870)
- External state dir: `~/.autonomous-forever-state/` (env: `AUTONOMOUS_TEAM_STATE_DIR`)
- Worktree base: `.claude/worktrees/agent-<id>/`
