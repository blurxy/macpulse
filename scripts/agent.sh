#!/bin/sh
# Run MacPulse under launchd so it starts at login and comes back after a crash or kill.
# A Quit from its menu exits cleanly and stays quit until the next login or `scripts/agent.sh start`.
#
#   scripts/agent.sh install    write the LaunchAgent and start it (run after scripts/bundle.sh)
#   scripts/agent.sh start      start it again after a Quit
#   scripts/agent.sh restart    restart it (e.g. after rebuilding or editing config.json)
#   scripts/agent.sh uninstall  stop it and remove the LaunchAgent
#
# Never start the binary from a shell: a shell-launched copy dies with that shell's session.
set -eu

label=app.macpulse.monitor
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
cd "$(dirname "$0")/.."
binary="$(pwd)/build/MacPulse.app/Contents/MacOS/MacPulse"

case "${1:-}" in
install)
    [ -x "$binary" ] || { echo "Build first: scripts/bundle.sh" >&2; exit 1; }
    launchctl bootout "$domain/$label" 2>/dev/null || true
    mkdir -p "$(dirname "$plist")"
    cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$label</string>
    <key>ProgramArguments</key><array><string>$binary</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST
    plutil -lint -s "$plist"
    launchctl bootstrap "$domain" "$plist"
    ;;
start) launchctl kickstart "$domain/$label" ;;
restart) launchctl kickstart -k "$domain/$label" ;;
uninstall)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    ;;
*) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac
