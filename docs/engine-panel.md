# The engine panel

A panel beside the chat that shows what the engine is doing. It is part of the
fulcrumaxe Claude Code plugin and only reads.

## What it shows

| Section | Where it comes from |
|---|---|
| Weekly usage | The session's own weekly rate-limit figure and its reset time in your time zone. "Not known yet" until the session has one. It is never estimated. |
| Waiting for you | Open `needs-boss` items as the team-log poll last recorded them in the state folder, with the age of that record. Each one says what it is about, from `engine-asks.json` there: the words after "needs-boss", or a labelled issue's title, cut to 120 characters with anything that looks like a key or token masked. The poll writes that file (readable by you only) and nothing else reads it into events. Only comments by the repository's owner, members, collaborators or the engine's own account are quoted; others are counted, not quoted, and listed last. A labelled issue opened by someone else shows their login beside its title. |
| Agents | This session's own agent list, with the Discussion number from the engine's `engine-events.jsonl`. Agents the engine recorded that are not in this session are listed once, marked as such. |
| Today's goal | `.autonomous-team/PLAN-<today>.md`: the list under a heading with the word "goal", else the P0 list, else P1. With no plan for today, one line says which day the last one is from. |
| Engine today / 7 days | `panel-stats.json` in the state folder, which the engine writes after a merge and at each loop tick (`fx_engine/panel_stats.py`). Left out while there is no such file, for example without `duckdb`. See below. |

## The figures

"Today" starts at local midnight; "7 days" is today and the six days before.
The title says how old the figures are. "Not measured" means the engine recorded
nothing it can vouch for, which is not the same as zero. There are no hours
worked, costs or quality scores: the engine does not measure them well enough.

| Line | Counts | Does not count |
|---|---|---|
| PRs merged | Different PR numbers, each counted when the post-merge hook first recorded it; the same count as the usage report's `prs_merged`. | Merges made without the hook. |
| Median open to merge | Time from opening a PR to the hook's first record of it, for PRs first recorded in the 7 days. | PRs whose opening time was not known. |
| Repair rounds per PR | How often the `code-review-needs-fix` label was put on each merged PR: the average, and how many never got it. Zeros are shown only once the store holds at least one repair. | Security or acceptance findings, fixes made without the label, PRs where the lookup failed. |

Agent and review figures are not shown yet: the records of agent runs are not
reliable enough to count.

A state folder shared by several projects mixes their figures.

It looks like this. When the pane is too short, lists are cut with "+n more",
the agents first, so that the headings stay in view:

```
Weekly usage
92% used as of the last answer
resets Thu 31 Dec 05:00 (UTC-7)

Waiting for you (2)
Which hosting plan do we take? · #40
the merge is blocked by a red check · PR #52
record changed 3h 0m ago · loop last ran 10m ago

Agents (6)
executor D#21 · 12m · Build the engine panel
code-reviewer · 3m · Review PR 52
+4 more

Today's goal
No plan for today (last: 2026-12-21)

Engine today / 7 days (5m ago)
PRs merged: 2 today · 14 in 7 days
Median open to merge: 3h 10m (7 days)
Repair rounds per PR: 0.6 · 9 of 14 needed none

checked Wed 30 Dec 14:00 (UTC-7)
```

The state folder is found as the engine finds it: `AUTONOMOUS_TEAM_STATE_DIR`,
then `state_dir` in `.autonomous-team/project.json`.

"Waiting for you" is only as fresh as the last loop run: the panel makes no
network call. It does not include pull requests that carry the `needs-boss`
label without a team-log line, or Discussions waiting for an answer.

## Open, close, turn off

Install or update the plugin, then start a session in the project folder:

```
/plugin marketplace update fulcrumaxe
```

The first time, the panel opens by itself only on a terminal 144 columns or
wider. Once you have opened it with `/engine-panel`, 110 columns are enough.
When it has not opened by itself, a single status line stands in:

```
Engine: 2 agents · 1 waiting for you · week 42% · /engine-panel
```

`/engine-panel` opens it at any width, and closes it again. Closing it, with the
command or the panel's close mark, also removes the status line and keeps it
closed in this project until you run the command again. To turn it off
altogether, disable the fulcrumaxe plugin in `/plugin` (that turns off its
agents and commands too).

An install made with `loop-bootstrap/bootstrap.sh` alone does not load the panel.
Install the plugin as well, or start the session with
`claude --plugin-dir <engine checkout>`.

## What it is not

It is not a security barrier: it blocks nothing and checks nothing. It works only
while a session is open. It writes nothing to the project or the engine's state
(it remembers "closed" in the plugin's own store), starts no program and reads no
secrets or transcripts.
