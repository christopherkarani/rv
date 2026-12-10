#!/bin/sh
# guest/s4-probe.sh LABEL — what this session can open and reach (spike S4).
# Run it from the root agent's session (through sshd, as rv box --mac does
# today) and from the logged-in session's agent, with auto-login on and off.
. "$RVSPIKE/guest/lib.sh"
LABEL="$1"
uid="$(id -u)"
row S4 session INFO "manager=$(launchctl managername 2>&1) console_user=$(stat -f%Su /dev/console) share_readable=$([ -r "$RVSPIKE/guest/lib.sh" ] && echo yes || echo no)"
check S4 gui-domain-exists 20 launchctl print "gui/$uid"

# Opening apps.
check S4 open-calculator 30 open -a Calculator
sleep 2
check S4 calculator-running 10 pgrep -x Calculator
check S4 open-simulator 60 open -a Simulator
sleep 5
check S4 simulator-running 10 pgrep -x Simulator
udid="$(first_iphone)"
if [ -n "$udid" ]; then
  check S4 simctl-boot 240 sh -c "xcrun simctl boot $udid 2>&1 | grep -v 'current state: Booted'; xcrun simctl bootstatus $udid -b"
  check S4 simctl-launch-safari 60 xcrun simctl launch "$udid" com.apple.mobilesafari
  check S4 simctl-screenshot 60 xcrun simctl io "$udid" screenshot "/tmp/s4-sim-$LABEL.png"
fi

# The screen and other apps (needed later for computer use; each has its own permission).
check S4 screencapture 30 screencapture -x "/tmp/s4-screen-$LABEL.png"
row S4 screencapture-size INFO "$(stat -f%z "/tmp/s4-screen-$LABEL.png" 2>/dev/null || echo 0) bytes"
check S4 applescript-system-events 30 osascript -e 'tell application "System Events" to get name of first process whose frontmost is true'
check S4 applescript-finder 30 osascript -e 'tell application "Finder" to get name of startup disk'

# The keychain (only matters if an agent signs in inside the box).
row S4 keychain-default INFO "$(security default-keychain 2>&1)"
row S4 keychain-info INFO "$(security show-keychain-info 2>&1)"
check S4 keychain-add 20 security add-generic-password -U -s "rvspike-$LABEL" -a rv -w spike-secret
check S4 keychain-find 20 sh -c "security find-generic-password -s rvspike-$LABEL -w | grep -q spike-secret"
if ! security find-generic-password -s "rvspike-$LABEL" -w >/dev/null 2>&1; then
  check S4 keychain-unlock 20 security unlock-keychain -p "$(cat "$RVSPIKE/secret/password")" "$HOME/Library/Keychains/login.keychain-db"
  check S4 keychain-add-after-unlock 20 security add-generic-password -U -s "rvspike-$LABEL" -a rv -w spike-secret
  check S4 keychain-find-after-unlock 20 sh -c "security find-generic-password -s rvspike-$LABEL -w | grep -q spike-secret"
fi

# From a session outside the login session: borrow it with launchctl asuser.
if [ "$(launchctl managername 2>/dev/null)" != Aqua ]; then
  check S4 asuser-open-textedit 30 asroot launchctl asuser "$uid" sudo -u rv open -a TextEdit
  sleep 2
  check S4 asuser-textedit-running 10 pgrep -x TextEdit
fi
