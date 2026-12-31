#!/usr/bin/env bash
# Sourced. With no person at the terminal, git that lacks a login fails with a
# message: no password window, and no question nobody will answer.
#
# "A person" is a terminal on stdin. Hooks, timers and agents have none; a
# script somebody starts by hand keeps its prompts. A credential helper can
# still show its own window (an unlock dialog of the system keyring, say).
if [ ! -t 0 ]; then
  export GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=true SSH_ASKPASS= SSH_ASKPASS_REQUIRE=never
  export GCM_INTERACTIVE=never # git-credential-manager's own window
fi
