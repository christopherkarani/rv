#!/usr/bin/env bash
# Scripts/spikes/macbox/s2b-build-test.sh — spike S2, part 2: build and run
# Simulator tests in the guest. About 30 minutes. Needs S2 part 1.
# Proves: swift build, swift test and xcodebuild test on an iOS Simulator
# work from an agent's session. Compares: project on the guest's disk against
# the shared folder (decision Q1), with and without Seatbelt (architecture
# choice 2), with and without a logged-in user (does the image need auto-login).
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
build="/bin/sh \$RVSPIKE/guest/s2-build-test.sh"
vm s2b-login <<CMDS
note S2 part 2: user logged in, no Seatbelt, project on the guest's disk
profile none
exec $build login-noseatbelt-guestdisk
note the same, project in the folder shared with the host
exec $build login-noseatbelt-share share
note the same, under rv's guest Seatbelt profile
profile rv
exec $build login-seatbelt-guestdisk
profile none
exec /bin/sh \$RVSPIKE/guest/autologin.sh off
CMDS
vm s2b-nologin <<CMDS
note S2 part 2: nobody logged in (as rv's image is today)
profile none
exec $build nologin-noseatbelt-guestdisk
exec /bin/sh \$RVSPIKE/guest/s4-probe.sh nologin-sshd
exec /bin/sh \$RVSPIKE/guest/autologin.sh on
CMDS
summary
printf '\nS2 table:\n'
grep -h 'spike=S2' "$RESULTS"/s2*.log | sed -E 's/@@ row spike=S2 label=([^ ]+) name=([^ ]+) result=([^ ]+) detail="([^"]*)".*/\1 | \2 | \3 | \4/' | cut -c1-170
