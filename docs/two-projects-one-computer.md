# Two projects on one computer

Each project keeps its records in its own state folder, and every name the
engine puts somewhere the whole computer shares (files in `/tmp`, tmux
sessions, timers) ends in a project key: the folder name and a short hash of the
main checkout's path. `python3 fx_engine/project_key.py` prints it. All
worktrees of a project share its key; moving a project gives it a new one.

Three things are shared beyond the engine's reach. Claude Code names its
per-project folder under `~/.claude/projects` after the path with every
punctuation mark turned into "-", so `/x/a/b` and `/x/a-b` share one; do not keep
two projects at such a pair of paths. The agent-to-agent broker listens on one
port (8830, `A2A_PORT`) for whoever starts it. The optional bash retry warning
hook (`scripts/install-bash-retry-warn-hook.sh`) is registered in
`~/.claude/settings.json`, which every project on the computer reads.
