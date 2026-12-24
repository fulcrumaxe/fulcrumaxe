# Two projects on one computer

Each project keeps its records in its own state folder. Its pipes, locks, caches,
logs and tmux sessions carry a project key: the folder name and a short hash of
the main checkout's path. `python3 fx_engine/project_key.py` prints it (in a
project install, `python3 .fulcrumaxe/engine/fx_engine/project_key.py`). All
worktrees of a project share its key; moving a project gives it a new one.

The snapshot refresh timer (`scripts/install-snapshot-timer.sh`) carries the key
too. Installing or removing it touches only this project's units; a timer that
nothing shows to be this project's is left alone and named. The dashboard scripts
stop only a process they recorded themselves, never whatever holds the port.

Pipes, locks, caches and logs live in one folder per project, printed by the same
script with `dir`: `~/.fulcrumaxe-run/<key>`, the same for cron, a shell and a
TUI. It is private to you (mode 0700); if it is a link,
someone else's, or writable by others, the engine says so and puts nothing there.
tmux sessions carry the key in their name.

Before this, every project used one pipe, `/tmp/af-trigger.fifo`. Nothing is
written to it any more. While this project's own TUI from before an update still
has it open, scheduled runs are skipped with a message: restart the TUI. Whatever
else is under that name is left alone and the run goes without the TUI. Without
`/proc` (macOS) the old TUI is not noticed, so restart it after updating.

One limit of the key: it belongs to the git repository. Two installs in two
subfolders of one repository get the same one, so install once per repository.

Three things are shared beyond the engine's reach. Claude Code names its
per-project folder under `~/.claude/projects` after the path with every
punctuation mark turned into "-", so `/x/a/b` and `/x/a-b` share one; do not keep
two projects at such a pair of paths. The agent-to-agent broker listens on one
port (8830, `A2A_PORT`) for whoever starts it. The optional bash retry warning
hook (`scripts/install-bash-retry-warn-hook.sh`) is registered in
`~/.claude/settings.json`, which every project on the computer reads.
