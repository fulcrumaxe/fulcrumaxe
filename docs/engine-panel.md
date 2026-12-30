# The engine panel

A panel beside the chat that shows what the engine is doing. It is part of the
fulcrumaxe Claude Code plugin and only reads.

## What it shows

| Section | Where it comes from |
|---|---|
| Today's goal | `.autonomous-team/PLAN-<today>.md`, else the newest plan (marked OLD). The list under a heading with the word "goal", else the P0 list, else P1. |
| Agents | This session's own agent list, with the Discussion number from the engine's `engine-events.jsonl`. Agents the engine recorded that are not in this session are listed once, marked as such. |
| Waiting for you | Open `needs-boss` items as the team-log poll last recorded them in the state folder, with the age of that record. |
| Weekly usage | The session's own weekly rate-limit figure and its reset time in your time zone. "Not known yet" until the session has one. It is never estimated. |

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
