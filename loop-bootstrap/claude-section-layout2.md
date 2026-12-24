<!-- FULCRUMAXE:BEGIN v2 -->
## Fulcrumaxe engine

This repo has the Fulcrumaxe autonomous-team engine installed. The engine's files live in
`.fulcrumaxe/engine/` (its scripts, hooks, Python package and templates); the project's own
files are not touched. Its agents are `.claude/agents/fx-*.md` and its commands are
`.claude/commands/fx-*.md`. This section is the engine's: it is replaced between the
`FULCRUMAXE` markers on update and removed with the engine; text outside the markers is yours.

Commands: `/fx-start-the-day` (morning ritual), `/fx-coldstart` (onboarding), `/fx-update`
(bring the engine current).

**A new idea gets a Spec first.** A new idea goes to `project-manager`, which writes the Discussion and the Spec. Publish it if it is new, show it to the person and wait for their yes. After their yes, mark it ready (`python3 .fulcrumaxe/engine/scripts/publish-discussions.py ready <N>`), and only then start an `executor`: `bash .fulcrumaxe/engine/scripts/spawn-agent.sh --role executor --discussion <N> --task-prompt "<what to build>"`. Never write the Spec yourself in an executor's brief.

The Team Lead protocol, the merge rules and the hard stops are in
`.fulcrumaxe/engine/PROTOCOL.md`:

@.fulcrumaxe/engine/PROTOCOL.md
<!-- FULCRUMAXE:END -->
