#!/bin/bash
# Start the Assistant backend daemon in the background.
#
# Usage:
#   start            (alias -> this script)
#
# What it does:
#   1. Writes ~/.config/personal-assistant/config.json if it is missing
#      (generates a random token, mode 0600). The app reads this file.
#   2. Launches assistant_api.py in the background, logging to
#      ~/Library/Logs/PersonalAssistant/daemon.log
#   3. Records the PID in ~/.config/personal-assistant/daemon.pid
#
# No LaunchAgent, no auto-start on login. You control it with `start` / `stop`.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PYTHON="$PROJECT_ROOT/.venv/bin/python3"
[[ -x "$PYTHON" ]] || PYTHON="python3"
ASSISTANT_API="$PROJECT_ROOT/assistant_api.py"

CONFIG_DIR="$HOME/.config/personal-assistant"
CONFIG_FILE="$CONFIG_DIR/config.json"
PID_FILE="$CONFIG_DIR/daemon.pid"
LOG_DIR="$HOME/Library/Logs/PersonalAssistant"
LOG_FILE="$LOG_DIR/daemon.log"

# ── 1. Config (generate token if missing) ────────────────────────────────
mkdir -p "$CONFIG_DIR"
if [[ ! -f "$CONFIG_FILE" ]]; then
    TOKEN=$(python3 -c "import secrets; print(secrets.token_urlsafe(48))")
    python3 -c "
import json, os
with open('$CONFIG_FILE', 'w') as f:
    json.dump({'host': '127.0.0.1', 'port': 8765, 'token': '$TOKEN'}, f, indent=2)
os.chmod('$CONFIG_FILE', 0o600)
"
    echo "Wrote config: $CONFIG_FILE (mode 0600)"
fi

# ── 2. Already running? ───────────────────────────────────────────────────
if [[ -f "$PID_FILE" ]]; then
    OLD_PID="$(cat "$PID_FILE" 2>/dev/null || true)"
    if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
        echo "Daemon already running (PID $OLD_PID)."
        exit 0
    fi
fi

# ── 3. Clear any stray daemon (e.g. from an old LaunchAgent) ─────────────
pkill -f "assistant_api.py" 2>/dev/null || true
rm -f "$PID_FILE"

# ── 4. Launch in the background ───────────────────────────────────────────
mkdir -p "$LOG_DIR"
nohup "$PYTHON" "$ASSISTANT_API" >>"$LOG_FILE" 2>&1 &
NEW_PID=$!
echo "$NEW_PID" > "$PID_FILE"

# Give it a moment to bind the port.
sleep 1
if kill -0 "$NEW_PID" 2>/dev/null; then
    echo "Daemon started (PID $NEW_PID). Logs: $LOG_FILE"
else
    echo "ERROR: daemon failed to start. Check $LOG_FILE"
    rm -f "$PID_FILE"
    exit 1
fi
