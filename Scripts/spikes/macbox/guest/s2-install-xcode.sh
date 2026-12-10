#!/bin/sh
# guest/s2-install-xcode.sh — copy the host's Xcode and iOS Simulator runtime
# into the guest and make them usable (spike S2, part 1).
# Shares the host must attach: rvxcode = the host's Xcode.app (read-only),
# rvsim = the folder holding the Simulator runtime image (read-only).
# $RVSPIKE/secret/sim-image names the runtime image file inside rvsim.
. "$RVSPIKE/guest/lib.sh"
LABEL=install

row S2 guest INFO "macOS $(sw_vers -productVersion) free_gb=$(df -g / | awk 'NR==2{print $4}')"
mount_share rvxcode || { row S2 mount-xcode FAIL "cannot mount the Xcode share"; exit 1; }

# Idea from the Tart review: does Xcode run from a read-only volume at all?
check S2 xcode-from-readonly-share 120 env DEVELOPER_DIR=/Volumes/rvxcode/Contents/Developer xcodebuild -version

if [ -d /Applications/Xcode.app ]; then
  row S2 copy-xcode INFO "already in /Applications, skipped"
else
  timed S2 copy-xcode ditto /Volumes/rvxcode /Applications/Xcode.app || exit 1
fi
row S2 xcode-size INFO "$(du -sg /Applications/Xcode.app | cut -f1) GB"
timed S2 xcode-select asroot xcode-select -s /Applications/Xcode.app/Contents/Developer
timed S2 license asroot xcodebuild -license accept
timed S2 first-launch asroot xcodebuild -runFirstLaunch
check S2 xcodebuild-version 60 xcodebuild -version
check S2 swift-version 60 swift --version

# The Simulator runtime.
if xcrun simctl list runtimes 2>/dev/null | grep -q iOS; then
  row S2 sim-runtime INFO "an iOS runtime is already installed"
elif [ -f "$RVSPIKE/secret/sim-image" ] && mount_share rvsim; then
  image="/Volumes/rvsim/$(cat "$RVSPIKE/secret/sim-image")"
  row S2 sim-image INFO "$image $(du -sg "$image" 2>/dev/null | cut -f1) GB"
  timed S2 sim-runtime-add xcrun simctl runtime add "$image"
else
  row S2 sim-runtime FAIL "no runtime image was shared; with a network card: xcodebuild -downloadPlatform iOS"
fi
xcrun simctl runtime list 2>&1 | sed 's/^/  /'
check S2 sim-runtime-listed 60 sh -c 'xcrun simctl list runtimes | grep iOS'
timed S2 dyld-cache-update xcrun simctl runtime dyld_shared_cache update --all
udid="$(first_iphone)"
row S2 first-iphone "$([ -n "$udid" ] && echo PASS || echo FAIL)" "${udid:-no iPhone simulator device exists}"
row S2 guest-after INFO "free_gb=$(df -g / | awk 'NR==2{print $4}')"
