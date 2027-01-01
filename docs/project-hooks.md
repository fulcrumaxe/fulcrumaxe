# What a project can add to the engine's steps

A project sometimes needs a step of its own that an engine update must not
overwrite. It keeps the script in its own tree and names it in
`.autonomous-team/config.json`:

```json
"project_hooks": {
  "test_router": "scripts/local/route-tests.sh",
  "post_merge_dir": "scripts/local/post-merge.d",
  "start_the_day_dir": "scripts/local/start-the-day.d",
  "routing_ledger": "scripts/local/routing-ledger.json",
  "gate1_checker": "scripts/local/check-gate1.sh",
  "merge_gate": "scripts/local/merge-gate.sh",
  "merge_handoff": "scripts/local/enqueue.sh",
  "timeout_seconds": 300
}
```

Every path is inside the project; one that is a link leaving it is refused. The
setting and the file are read from the main checkout, never from the tree of the
pull request under test. A setting that is left out is off.

These scripts are your project's own code and run as you: the folder scripts see
your environment, tokens included, and their output is not filtered. Scripts run
only where the `timeout` command exists: without it a check refuses and a report
script is skipped with a warning.

| Setting | Kind | If it fails, or is named and missing |
|---|---|---|
| `test_router` | check | the test run is refused |
| `gate1_checker` | check | the receipt it would vouch for is refused |
| `merge_gate`, `merge_handoff` | check | the merge is refused |
| `plane_mirror_scan_hook` | check | the push is refused |
| `post_merge_dir` | report | said, and the run goes on |
| `start_the_day_dir` | report | said, and the run goes on |
| `routing_ledger` | report | said; only the engine's ledger counts |

`timeout_seconds` (1 to 14400, default 300) bounds each script named here: the
router's `route` call, the merge scripts and each script in the two folders.
When it is set it also bounds the router's test run.

## test_router

`bash <script> route <list-file>` runs in the main checkout. The list file holds
the changed paths, one per line; the script prints the ones it has tests for.
`bash <script> run <tree> <list-file>` then runs those tests in `<tree>` and
exits non-zero if they fail. Time limit: `timeout_seconds` of the main checkout
when set, else `RUN_PR_TESTS_PROJECT_TIMEOUT`, 900. Limits the script sets on
its own suites still apply inside it, and the lower one wins.

The router adds coverage and replaces none. It can take a file that no engine
suite claims, or one that was going to the project's test command; when it takes
all of those, that command is not run. It cannot take an engine file,
`config.json` or itself.

## gate1_checker

For a project that records Gate 1 from somewhere else, such as its own CI
runs. The engine does not write such a receipt: the project's script does, at
the engine's receipt path, as JSON with `"source": "<name>"` and
`"caller": {"pr": N, "repo": "owner/name", "pr_head_sha": "<sha>"}`; other keys
are its own. Without this setting such a receipt is refused.

At every check the engine runs `bash <script> <repo> <pr> <head-sha> <base-sha>
<receipt-path>`, where the base sha is the tip of the base branch now. It must
exit 0 and print exactly one object, with these values back:

```json
{"ok": true, "repo": "owner/name", "pr": 7, "head_sha": "…", "base_sha": "…", "receipt": "…"}
```

Its own messages go to stderr. The engine's rules stay: the pull request is open
at that head, nothing records a partial run, and its body does not say Gate 1
N/A. A merge says which checker vouched and writes a `gate1_external_checker`
audit row. What the checker accepts is the project's responsibility.

The checker sees your environment, tokens included. With its yes, a change to
`config.json` or to the checker itself needs no ledger entry: the line "this
change alters what runs on your computer after the merge" is what is left. If
either differs in the main checkout from the main branch, one line says so.

## merge_gate and merge_handoff

Both run `bash <script> <repo> <pr> <head-sha> <discussion> <plane>` in the main
checkout, within `timeout_seconds`, with your environment. What they print goes
to stderr: stdout is the wrapper's own.

`merge_gate` is a check of your own after all of the engine's, also under
`--check-only`. Anything but exit 0 refuses.

`merge_handoff` replaces the merge step, for a merge queue say, after every
gate, the cloud decision and the last look at the head. Your script must merge
only the head it is given, and may be called more than once for one pull
request. Exit 0: handed off, not merged, and no post-merge hook (run
`post-merge-hook.sh --pr N` once it is merged). Exit 3 is passed on as the
wrapper's own. Anything else refuses. After 0 or 3 the wrapper prints
`MERGE_HANDOFF exit=N`; exit 3 without that line is the cloud asking. With the
setting, no `--force` flag is accepted for a code-plane pull request; a pull
request on the other plane is merged as usual.

Both scripts are told how the run was asked: `FX_MERGE_CHECK_ONLY` (`true` or
`false`; write nothing when `true`), `FX_MERGE_FORCE` (the `--force` flags used,
by name, space separated) and `FX_MERGE_BYPASS_REASON_GIVEN` (`true` or
`false`).

To give them an exception (the run a fix answers, say), set
`FX_MERGE_EXCEPTION="<pr>:<text>"`. Gate and handoff both get `<text>` in that
variable and must each check it: what lets a change past the gate reaches the
handoff too, and a queue may use it to jump. It is refused for another pull
request, printed, and written as a `merge_exception` audit row.

A ruleset with GitHub's merge queue can ask for contexts that only report in
the queue. With `merge_handoff` set, such a ruleset on the target branch, and
your own `ci.required_checks` committed on the default branch, the CI gate
requires your list; every other context the ruleset asks for is left to the queue
while it is absent or running, and named. One that is red, cancelled, skipped or
neutral refuses: GitHub counts skipped and neutral as passed. Without all three,
when branch protection cannot be read, under `--check-only` and on the other
plane, every context is required.

What that asks of your workflows and queue:

- A job that belongs only in the queue is triggered by `merge_group` alone.
- A context left to the queue must be unable to skip there (`if: always()` and a
  look at the results of what it `needs`), or belongs in `ci.required_checks`.
- Keep the queue's "Only merge non-failing pull requests" setting on.
- Your handoff script must not use a token that may go around the ruleset: what
  is left to the queue is only checked if the merge goes through it.

With either setting the engine loops do not merge: use `merge-and-hook.sh`. A
line says when the config or either script, as they count, differ from the main
branch, also with neither set, and a name under `project_hooks` that is not a
setting is warned about.

## The scan hook

`plane_mirror_scan_hook`, a top-level setting, is an extra check before a push
in a project that mirrors a public repository: see
[two-repositories.md](two-repositories.md#the-scan-hook).

## post_merge_dir

Every `*.sh` in the folder, in name order, after the merge and after the main
checkout was pulled. It may run again when the post-merge hook is run again.

| Variable | Meaning |
|---|---|
| `FX_MERGED_PR`, `FX_MERGED_PLANE` | what was merged |
| `FX_SYNC_PUSHED` | `yes` if the mirror sync pushed to private main; `no`; `unknown` if an earlier run did that step |
| `FX_SYNC_FROM`, `FX_SYNC_TO` | private main before and after that push |
| `FX_MAIN_PULL` | `ok`, `failed` or `unknown` |

## start_the_day_dir

Every `*.sh` in the folder, at the end of `start-the-day.sh`. The short summary
lists a failed or skipped script under "Problems" but does not show a script's
own output; `FX_START_DAY_FULL=1` shows everything, or print a line with
`[WARN]` in it to have it listed.

## routing_ledger

The same shape as `scripts/ci/gate1-routing-ledger.json`, added to it: `ledger`
maps an exact path to why it needs no test. It may also hold `patterns`, a glob
to a reason, which covers only `.md`, `.json` and `.txt` files. A pattern never
covers a path with a part starting with a dot, `CLAUDE.md`, `AGENTS.md` or
`SKILL.md`, anything under `agents/`, `skills/`, `commands/`, `prompts/`,
`hooks/`, `scripts/` or `loop-bootstrap/`, a manifest, lockfile or build and
deploy setting (`package.json`, `vercel.json`, `tsconfig.json`, `*.config.json`
and the like), your hook files or the ledger itself. An exact entry still
counts. A reason is a non-empty text. A `.py` file is never covered. Links are
followed before the comparison.

A guarded file is `.autonomous-team/config.json` or a file the config names as a
hook, router, scan or ledger, or is in a named folder. A folder above one counts
as that file, and a rename counts under both names. Whenever a change touches
one, the merge check says "this change alters what runs on your computer after
the merge: ...", also in the receipt and in the `--check-only` answer
(`notice`). "Always need their own cover" below holds in a project without a
test command of its own. With one, that command takes every file, so this line
is all there is and the reviewer decides.

A deleted test script, or the old name of a renamed one, runs nothing and needs
cover like any file no test claims. From the pull request's file list the merge
check says "this change removes tests: ..." (deleted files, and old names of
renames to a name that is no test, going by the usual names: `test_*.py`,
`*_test.*`, `*.test.*`, `*.spec.*`, files under `test/`, `tests/`, `spec/`,
`__tests__/`), also in `notice`; it says
"was not checked" where it cannot work that or what runs after the merge out.
Not covered: names that differ only in upper
and lower case count as different files, though a Mac's disk treats them as one.

A change with no tested file needs every file covered. When a test covers some
file of the change, the others do not stop the merge; they are listed as "no
test covers: ..." and kept in the receipt. Always needing their own cover are
`.autonomous-team/config.json`, every file it names as a hook, router, scan or
ledger, and the ledger. A project that wants to be stricter does it in its own
Gate 1 checker. A renamed file counts under its old name too.
