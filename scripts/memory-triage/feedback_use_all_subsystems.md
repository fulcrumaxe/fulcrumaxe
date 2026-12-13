---
name: Use all built subsystems — don't skip protocol steps
description: Team Lead must run every coordination subsystem prescribed in CLAUDE.md, not just the bare minimum scan-and-spawn
type: feedback
tier: transferable
---
The Team Lead consistently skips most of the infrastructure built for the loop protocol. This wastes the work put into building circuit breakers, workflow resolution, agent memory, cost tracking, wiki sync, etc.

**Why:** The user built these subsystems specifically to make the autonomous team observable and controllable. Skipping them means no budget tracking, no circuit breaking, no memory injection, no cost visibility — the team runs blind.

**How to apply:** On every loop iteration, use the helper scripts:
- Before EACH spawn: build the prompt with `bash scripts/spawn-agent.sh ...`, which runs `pre-spawn-check.sh` itself (context, circuit breaker, budget). Do not hand-type `pre-spawn-check.sh` for a real spawn: it registers a fleet slot under the Team Lead's own long-lived process and that slot never expires, so the executor cap fills with ghost slots. For a probe that will not spawn, pass `--dry-run` or `--no-register`. If a spawn fails with no reason printed, list the fleet slots and free orphans by agent id (`fx_engine.fleet.concurrency.unregister`, or wait for `reap_stale`).
- After EACH agent completion: `bash scripts/post-agent-hook.sh --role <role> --discussion <N> --verdict <V> --input-tokens <N> --output-tokens <N>`
- After EACH PR merge: `bash scripts/post-merge-hook.sh --pr <N> --discussion <N>`
- Start of each iteration: `bash scripts/loop-preflight.sh` — gates, budget, registry sync

Never skip these. If a subsystem is broken, log a warning — don't silently ignore it.
