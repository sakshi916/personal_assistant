#!/bin/bash
# Stop the Assistant backend daemon.
#
# Usage:
#   stop            (alias -> this script)
#
# What it does:
#   1. Kills the daemon recorded in ~/.config/personal-assistant/daemon.pid
#   2. Kills any stray assistant_api.py process (e.g. from an old LaunchAgent)
#   3. Unloads any loaded LaunchAgent so nothing auto-starts on login
#   4. Removes the pid file

set -uo pipefail

CONFIG_DIR="$HOME/.config/personal-assistant"
PID_FILE="$CONFIG_DIR/daemon.pid"
LABEL="com.personal-assistant.daemon"
PLIST_DST="$HOME/Library/LaunchAgents/$LABEL.plist"

stopped=0

# ── 1. Kill the tracked PID ───────────────────────────────────────────────
if [[ -f "$PID_FILE" ]]; then
    PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [[ -n "$PID" ]] && kill -0 "$PID" 2>/dev/null; then
        kill "$PID" 2>/dev/null || true
        echo "Stopped daemon (PID $PID)."
        stopped=1
    fi
    rm -f "$PID_FILE"
fi

# ── 2. Kill any stray daemon ──────────────────────────────────────────────
if pkill -f "assistant_api.py" 2>/dev/null; then
    echo "Killed stray daemon process(es)."
    stopped=1
fi

# ── 3. Unload any LaunchAgent (prevents auto-start on login) ─────────────
if launchctl list 2>/dev/null | grep -q "$LABEL"; then
    launchctl unload "$PLIST_DST" 2>/dev/null || true
    echo "Unloaded LaunchAgent $LABEL."
    stopped=1
fi

if [[ $stopped -eq 0 ]]; then
    echo "Daemon is not running."
fi
