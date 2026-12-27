#!/usr/bin/env bash
# scripts/install-snapshot-timer.sh — install the 5-minute snapshot refresh timer.
#
# Idempotent: run it as many times as you like. It rewrites the two unit files,
# reloads, and re-enables. There is exactly one timer afterwards, never two.
#
# Why a systemd user timer and not cron: crontab is not on PATH on this NixOS
# host and the cron service is not enabled, so a cron entry would be
# unverifiable here and would need a system-level NixOS module edit. A user
# timer gives identical semantics with zero system-level change and is
# inspectable right now with `systemctl --user list-timers`.
#
# This installs a status-blob refresher. It does not re-enable the triggered
# loop; gates.loop_start stays false and nothing here spawns an agent.
#
# Usage:
#   bash scripts/install-snapshot-timer.sh            # install / re-install
#   bash scripts/install-snapshot-timer.sh --uninstall # stop, disable, remove

set -euo pipefail

# The units are written by fx_engine/snapshot_timer.py, named for this project.
# It touches another project's timer in neither direction.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACTION=install
[ "${1:-}" = "--uninstall" ] && ACTION=uninstall
exec python3 "$SCRIPT_DIR/../fx_engine/snapshot_timer.py" "$ACTION"
