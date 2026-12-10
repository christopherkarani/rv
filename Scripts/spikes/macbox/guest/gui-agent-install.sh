#!/bin/sh
# guest/gui-agent-install.sh — start the second agent inside the logged-in
# user's session (spike S4). It needs auto-login on; it starts at each login.
. "$RVSPIKE/guest/lib.sh"
LABEL=install
plist=/Library/LaunchAgents/dev.rv.macvm-gui-agent.plist
asroot tee "$plist" >/dev/null <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>dev.rv.macvm-gui-agent</string>
    <key>ProgramArguments</key>
    <array><string>/usr/local/libexec/rv-macvm-agent</string><string>gui-agent</string></array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key><true/>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
    <key>StandardErrorPath</key><string>/tmp/rv-macvm-gui-agent.log</string>
</dict>
</plist>
PLIST
asroot chown root:wheel "$plist"; asroot chmod 644 "$plist"
uid="$(id -u)"
asroot launchctl bootout "gui/$uid/dev.rv.macvm-gui-agent" >/dev/null 2>&1
asroot launchctl bootstrap "gui/$uid" "$plist" 2>&1
sleep 2
row S4 gui-agent-loaded "$(launchctl print "gui/$uid/dev.rv.macvm-gui-agent" >/dev/null 2>&1 && echo PASS || echo FAIL)" "$(cat /tmp/rv-macvm-gui-agent.log 2>/dev/null | tail -1) (if FAIL: no logged-in session yet; it loads at the next login)"
# Scripts for sessions of that agent, which may not be able to read the share.
mkdir -p /tmp/rvspike-gui && cp -R "$RVSPIKE/guest" /tmp/rvspike-gui/ && mkdir -p /tmp/rvspike-gui/secret && cp "$RVSPIKE/secret/password" /tmp/rvspike-gui/secret/
