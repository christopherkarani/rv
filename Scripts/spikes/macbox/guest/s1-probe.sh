#!/bin/sh
# guest/s1-probe.sh LABEL [PORT] — which tools get out of a guest with no
# network card (spike S1). Run once per mode; the session's HTTPS_PROXY and
# friends (or their absence) are part of the mode. Every probe is a row.
. "$RVSPIKE/guest/lib.sh"
LABEL="$1"; PORT="${2:-18080}"
WORK="/Users/rv/spike/s1"; mkdir -p "$WORK"
row S1 env INFO "HTTPS_PROXY=${HTTPS_PROXY:-unset} ALL_PROXY=${ALL_PROXY:-unset} xcode=$(xcode-select -p 2>/dev/null || echo none)"

# Tools that read the proxy variables.
check S1 curl 45 curl -sS -o /dev/null --max-time 30 https://example.com/
check S1 curl-http 45 curl -sS -o /dev/null --max-time 30 http://example.com/

# Apple's URL loading: system settings only, the variables are ignored.
check S1 nscurl 60 sh -c 'nscurl https://example.com/ >/dev/null'

if xcode-select -p >/dev/null 2>&1 && xcrun -f swiftc >/dev/null 2>&1; then
  [ -x "$WORK/urlprobe" ] || xcrun swiftc -O "$G/urlprobe.swift" -o "$WORK/urlprobe" 2>&1 | tail -3
  check S1 urlsession-default 60 "$WORK/urlprobe" https://example.com/
  check S1 urlsession-explicit-proxy 60 "$WORK/urlprobe" https://example.com/ 127.0.0.1 "$PORT"
  "$WORK/urlprobe" https://example.com/ 2>&1 | head -1 | { read -r line; row S1 network-path INFO "$line"; }

  check S1 git-ls-remote 60 git ls-remote https://github.com/apple/swift-argument-parser.git HEAD

  # SwiftPM, from nothing: no caches, no resolved file.
  sh "$G/mkfixture.sh" net "$WORK/net" >/dev/null
  rm -rf "$HOME/Library/Caches/org.swift.swiftpm" "$HOME/.swiftpm" "$HOME/Library/org.swift.swiftpm"
  ( cd "$WORK/net" && check S1 swift-package-resolve 300 swift package resolve )

  # Xcode's own package resolution (its own Git and URL loading).
  sh "$G/mkfixture.sh" net "$WORK/net-xcode" >/dev/null
  rm -rf "$HOME/Library/Developer/Xcode/DerivedData" "$HOME/Library/Caches/org.swift.swiftpm" "/tmp/spm-$LABEL"
  ( cd "$WORK/net-xcode" && check S1 xcodebuild-resolve 420 xcodebuild -resolvePackageDependencies -scheme SpikeKit -clonedSourcePackagesDirPath "/tmp/spm-$LABEL" )

  # Offline tools that are known to ask the network stack first.
  check S1 simctl-list 60 xcrun simctl list runtimes
  check S1 xcodebuild-showsdks 60 xcodebuild -showsdks
else
  row S1 xcode-probes INFO "skipped: Xcode is not in the guest yet (run S2 part 1 first)"
fi
