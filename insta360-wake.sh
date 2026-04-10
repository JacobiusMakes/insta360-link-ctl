#!/bin/bash
# insta360-wake — Manage Insta360 Link camera wake/keepalive
#
# Uses native USB re-enumerate to wake camera — NO Insta360 app needed!
#
# Commands:
#   insta360-wake              Wake camera (one-shot)
#   insta360-wake keepalive    Wake + keep alive (re-wake every 4 min)
#   insta360-wake stop         Stop keepalive daemon
#   insta360-wake status       Check camera state
#   insta360-wake install      Install LaunchAgent for auto-start on login
#   insta360-wake uninstall    Remove LaunchAgent

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BINARY="$SCRIPT_DIR/insta360-wake"
PID_FILE="/tmp/insta360-wake.pid"
LOG_FILE="/tmp/insta360-wake.log"
AGENT_LABEL="com.jacob.insta360-wake"
AGENT_PLIST="$HOME/Library/LaunchAgents/${AGENT_LABEL}.plist"

do_wake() {
    "$BINARY" 2>&1
}

do_keepalive() {
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "Keepalive already running (PID $(cat "$PID_FILE"))"
        return 0
    fi
    "$BINARY" --keepalive >> "$LOG_FILE" 2>&1 &
    echo $! > "$PID_FILE"
    echo "Keepalive started (PID $!, log: $LOG_FILE)"
}

do_stop() {
    if [ -f "$PID_FILE" ]; then
        local pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid"
            echo "Keepalive stopped (was PID $pid)"
        else
            echo "Keepalive not running (stale PID file)"
        fi
        rm -f "$PID_FILE"
    else
        echo "Keepalive not running"
    fi
}

do_status() {
    "$BINARY" --status
    if [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "Keepalive: RUNNING (PID $(cat "$PID_FILE"))"
    else
        echo "Keepalive: not running"
    fi
    if [ -f "$AGENT_PLIST" ]; then
        echo "LaunchAgent: INSTALLED (auto-start on login)"
    fi
}

do_install() {
    mkdir -p "$HOME/Library/LaunchAgents"
    cat > "$AGENT_PLIST" << PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${AGENT_LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${BINARY}</string>
        <string>--keepalive</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${LOG_FILE}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_FILE}</string>
</dict>
</plist>
PLIST

    launchctl load "$AGENT_PLIST" 2>/dev/null
    echo "LaunchAgent installed!"
    echo "  - Camera wakes automatically on login"
    echo "  - Stays alive with periodic re-enumerate"
    echo "  - Logs: $LOG_FILE"
    echo "  - Remove: insta360-wake uninstall"
}

do_uninstall() {
    if [ -f "$AGENT_PLIST" ]; then
        launchctl unload "$AGENT_PLIST" 2>/dev/null
        rm -f "$AGENT_PLIST"
        do_stop
        echo "LaunchAgent removed"
    else
        echo "LaunchAgent not installed"
    fi
}

case "${1:-wake}" in
    wake)                do_wake ;;
    keepalive|daemon)    do_keepalive ;;
    stop)                do_stop ;;
    status)              do_status ;;
    install)             do_install ;;
    uninstall)           do_uninstall ;;
    -h|--help)
        echo "insta360-wake — Wake Insta360 Link without the controller app"
        echo ""
        echo "  wake         One-shot wake (default)"
        echo "  keepalive    Wake + keep alive in background"
        echo "  stop         Stop keepalive daemon"
        echo "  status       Check camera/daemon state"
        echo "  install      Auto-start on login (LaunchAgent)"
        echo "  uninstall    Remove auto-start"
        ;;
    *)
        echo "Unknown: $1 (try --help)"
        exit 1
        ;;
esac
