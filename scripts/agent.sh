#!/bin/sh
# Run MacPulse under launchd so it starts at login and comes back after a crash or kill.
# A Quit from its menu exits cleanly and stays quit until the next login or `scripts/agent.sh start`.
#
#   scripts/agent.sh install    copy the bundle to ~/Applications and the MCP server to ~/.local/bin, write the LaunchAgent and start it (run after scripts/bundle.sh)
#   scripts/agent.sh start      start it again after a Quit
#   scripts/agent.sh restart    copy a rebuilt bundle and MCP server into place and restart the app (also after editing config.json)
#   scripts/agent.sh uninstall  stop it and remove the LaunchAgent
#
# Never start the binary from a shell: a shell-launched copy dies with that shell's session.
set -eu

label=app.macpulse.monitor
plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
cd "$(dirname "$0")/.."
built="$(pwd)/build/MacPulse.app"
# Run from ~/Applications: macOS refuses notification permission to bundles in temporary or unusual locations.
app="$HOME/Applications/MacPulse.app"
binary="$app/Contents/MacOS/MacPulse"
# MCP clients launch this path; scripts/bundle.sh builds it alongside the app.
built_mcp="$(pwd)/.build/release/macpulse-mcp"
mcp="$HOME/.local/bin/macpulse-mcp"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Check both build products before stopping anything, so a missing one never leaves the app down.
require_built() {
    [ -x "$built/Contents/MacOS/MacPulse" ] || { echo "Build first: scripts/bundle.sh" >&2; exit 1; }
    [ -x "$built_mcp" ] || { echo "Build first: scripts/bundle.sh (macpulse-mcp missing)" >&2; exit 1; }
}

copy_app() {
    mkdir -p "$HOME/Applications"
    rm -rf "$app.new"
    ditto "$built" "$app.new"
    codesign --verify "$app.new"
    rm -rf "$app"
    mv "$app.new" "$app"
    "$lsregister" -f "$app"
    copy_mcp
}

# Replace by rename so MCP servers already running keep their old file until their client restarts them.
copy_mcp() {
    mkdir -p "$(dirname "$mcp")"
    install -m 755 "$built_mcp" "$mcp.new"
    mv -f "$mcp.new" "$mcp"
}

case "${1:-}" in
install)
    require_built
    launchctl bootout "$domain/$label" 2>/dev/null || true
    copy_app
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
restart)
    if [ -f "$plist" ]; then
        require_built
        launchctl bootout "$domain/$label" 2>/dev/null || true
        copy_app
        launchctl bootstrap "$domain" "$plist"
    else
        echo "Not installed: scripts/agent.sh install" >&2; exit 1
    fi
    ;;
uninstall)
    launchctl bootout "$domain/$label" 2>/dev/null || true
    rm -f "$plist"
    ;;
*) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 64 ;;
esac
