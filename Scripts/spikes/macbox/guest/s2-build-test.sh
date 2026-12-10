#!/bin/sh
# guest/s2-build-test.sh LABEL [share] — build and test in the guest (spike S2, part 2).
# Default: the project is on the guest's own disk. With "share" it is in the
# folder shared with the host, which is how rv box --mac works today.
. "$RVSPIKE/guest/lib.sh"
LABEL="$1"
if [ "${2:-}" = share ]; then PROJECT="$RVSPIKE/fixture-app"; else PROJECT="/Users/rv/spike/app"; fi
row S2 session INFO "project=$PROJECT manager=$(launchctl managername 2>&1) console_user=$(stat -f%Su /dev/console)"
sh "$G/mkfixture.sh" app "$PROJECT" || exit 1
cd "$PROJECT" || exit 1
rm -rf .build "/tmp/dd-$LABEL"

timed S2 swift-build swift build
timed S2 swift-test swift test

udid="$(first_iphone)"
if [ -z "$udid" ]; then row S2 simulator FAIL "no iPhone simulator device"; exit 1; fi
timed S2 simctl-boot sh -c "xcrun simctl boot $udid 2>&1 | grep -v 'current state: Booted'; xcrun simctl bootstatus $udid -b"
timed S2 xcodebuild-test-simulator xcodebuild -scheme SpikeKit -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "/tmp/dd-$LABEL" test
# The second run shows the incremental cost an agent pays on every turn.
timed S2 xcodebuild-test-again xcodebuild -scheme SpikeKit -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "/tmp/dd-$LABEL" test
check S2 simctl-screenshot 60 xcrun simctl io "$udid" screenshot "/tmp/s2-$LABEL.png"
row S2 memory INFO "$(vm_stat | awk '/Pages (free|active|wired)/{printf "%s%s ", $1$2, $NF}') swap=$(sysctl -n vm.swapusage | tr -s ' ')"
