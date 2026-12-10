#!/usr/bin/env bash
# Scripts/spikes/macbox/s4-apps.sh — spike S4: what a session can open.
# About 20 minutes. Needs S2 (both parts; part 2 leaves auto-login on).
# Proves whether agent sessions can keep today's route (the root agent starts
# each command through the guest's sshd) or must start inside the logged-in
# user's session: opening apps, Simulator, the screen, AppleScript, keychain.
# Three sessions are compared: sshd route, sshd route under Seatbelt, and a
# second agent running as a LaunchAgent in the logged-in session.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
vm s4-apps <<CMDS
note S4: user logged in; session through sshd (today's route)
profile none
exec /bin/sh \$RVSPIKE/guest/s4-probe.sh login-sshd
profile rv
exec /bin/sh \$RVSPIKE/guest/s4-probe.sh login-sshd-seatbelt
profile none
note S4: the second agent, inside the logged-in session
exec /bin/sh \$RVSPIKE/guest/gui-agent-install.sh
agent gui
cwd /tmp/rvspike-gui
env RVSPIKE=/tmp/rvspike-gui
wait-agent 30
exec /bin/sh /tmp/rvspike-gui/guest/s4-probe.sh login-guiagent
exec /bin/sh /tmp/rvspike-gui/guest/s2-build-test.sh login-guiagent
agent root
cwd
unenv RVSPIKE
CMDS
summary
printf '\nS4 table:\n'
grep -h 'spike=S4' "$RESULTS"/s4-*.log "$RESULTS"/s2b-nologin.log 2>/dev/null | sed -E 's/@@ row spike=S4 label=([^ ]+) name=([^ ]+) result=([^ ]+).*/\1 \2 \3/' | sort -k2,2 -k1,1 | column -t
