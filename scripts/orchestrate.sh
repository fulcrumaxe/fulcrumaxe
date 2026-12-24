#!/usr/bin/env bash
# Launch a 3-pane tmux session for the autonomous team.
#
# Layout:
#   ┌────────────────────────┬──────────────────┐
#   │ Main: TUI (70%)        │ Debug: stderr    │
#   │ (start-tui.sh)         │ (tail -f logfile)│
#   ├────────────────────────┴──────────────────┤
#   │ Task Queue: watch now.md (20% height)     │
#   └───────────────────────────────────────────┘
#
# Usage: bash scripts/orchestrate.sh
# The session is named af-<project key>, one per project on the computer.
# Idempotent: attaches if this project's session already exists.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091  # scripts/lib/project-root.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/project-root.sh" || exit 1
# shellcheck disable=SC1091  # scripts/lib/project-key.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/project-key.sh" || exit 1
PROJECT_ROOT="$(fx_project_root)" || exit 1
FX_KEY="$(fx_project_key)" || exit 1
SESSION="af-$FX_KEY"
FX_DIR="$(fx_runtime_dir)" || exit 1
LOG_FILE="$FX_DIR/stderr.log"

# Check tmux is available
if ! command -v tmux &>/dev/null; then
  echo "ERROR: tmux is not installed. Install it and retry." >&2
  exit 1
fi

# If session already exists, just attach and exit. "=" asks for that exact name:
# tmux otherwise matches "af" against every project's "af-..." session.
if tmux has-session -t "=$SESSION" 2>/dev/null; then
  echo "Session '$SESSION' already exists — attaching."
  exec tmux attach-session -t "=$SESSION"
fi

# A session started before an update is called "af", whoever it belongs to. It is
# this project's when it was started in this folder; another one is left alone.
if tmux has-session -t "=af" 2>/dev/null; then
  OLD_DIR="$(tmux display-message -p -t "=af:" '#{session_path}' 2>/dev/null || true)"
  if [ -n "$OLD_DIR" ] && [ "$(readlink -f "$OLD_DIR")" = "$(readlink -f "$REPO_DIR")" ]; then
    echo "This project's session from before the update ('af') is still running — attaching."
    echo "Scheduled runs still reach it. Close it and run this again to get '$SESSION'."
    exec tmux attach-session -t "=af"
  fi
  echo "A session 'af' started in ${OLD_DIR:-another folder} is not this project's; leaving it alone."
fi

# Ensure the log file exists so tail -f doesn't fail on startup
touch "$LOG_FILE"

# Source env so the pane commands can inherit the environment if needed
# (each pane re-sources env-bootstrap.sh via start-tui.sh, but this sets
#  REPO_DIR for the watch pane's relative path)
export REPO_DIR

# Create session detached, starting in REPO_DIR
tmux new-session -d -s "$SESSION" -c "$REPO_DIR"

# --- Main pane (pane 0): will be the left/top section ---
# Split bottom strip (20% of total height) for task queue pane
tmux split-window -v -p 20 -t "$SESSION:0.0" -c "$REPO_DIR"
# Pane 0 = top, Pane 1 = bottom strip

# Split the top pane vertically: left 70%, right 30% for debug
tmux split-window -h -p 30 -t "$SESSION:0.0" -c "$REPO_DIR"
# Pane 0 = top-left (main TUI), Pane 1 = top-right (debug), Pane 2 = bottom (task)

# --- Send commands to each pane ---

# Debug pane (top-right, pane 1): tail the stderr log
tmux send-keys -t "$SESSION:0.1" "tail -f $LOG_FILE" Enter

# Task pane (bottom, pane 2): watch now.md every 5 seconds
tmux send-keys -t "$SESSION:0.2" \
  "watch -n 5 'cat $PROJECT_ROOT/.autonomous-team/now.md 2>/dev/null || echo \"(no now.md yet)\"'" Enter

# Main pane (top-left, pane 0): run TUI, redirect stderr to log file
tmux send-keys -t "$SESSION:0.0" \
  "bash $REPO_DIR/scripts/start-tui.sh 2>$LOG_FILE" Enter

# Focus the main (TUI) pane
tmux select-pane -t "$SESSION:0.0"

# Attach to the session
exec tmux attach-session -t "$SESSION"
