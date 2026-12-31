# Proposal: Gate 1 from a CI run, built into the engine

Not built. A project that needs this today writes its own receipt and names a
`gate1_checker` (see [project-hooks.md](../project-hooks.md)).

A project would set, with no default that widens anything:
`"gate1_ci": {"workflow": ".github/workflows/ci.yml", "jobs": ["test"], "steps": {"test": ["Run tests"]}, "covers": ["src/**", "tests/**"]}`
and run `gate1-invoke.sh --pr N --from-ci-run RUN_ID`.

A receipt would be written only if all of these hold:

1. The pull request is open, and the run is in the same repository, not a fork.
2. The run is a `pull_request` run of exactly that workflow, lists this pull
   request and ran its current head.
3. It completed successfully. The latest attempt's job list is complete, every
   job succeeded (skipped is not a pass), and each named job appears once with
   its named steps successful.
4. The base commit the run tested is the base branch's current tip.
5. Every changed path, old names of renames included, matches `covers`.
6. No changed path is under `.github/`, is engine code or is
   `.autonomous-team/config.json`, whatever `covers` says.
7. The file list is below GitHub's cap. Any API error or unexpected response
   refuses.

It is weaker than a local run in one way: the workflow and tests run as the
pull request wrote them. It catches mistakes and stale runs, not a hostile
author.

A project without the setting would notice nothing. Size: about 1,800 lines with
tests. Without also accepting a moved base that touches no common file, a busy
queue rejects most runs.
