#!/usr/bin/env bash
# Scripts/spikes/macbox/01-build.sh — build this branch's rv-macvm and
# rv-macvm-agent into $SPIKE_ROOT/bin. About 5 to 10 minutes the first time.
# Writes only inside this checkout's Packages/rv-microvm/.build and SPIKE_ROOT.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
PACKAGE="$REPO/Packages/rv-microvm"
mkdir -p "$BIN" "$WS" "$RESULTS" "$SPIKE_ROOT/spike"
for product in rv-macvm rv-macvm-agent; do
  step "swift build $product"
  "$REPO/Scripts/swift-6.4" build --package-path "$PACKAGE" -c debug --product "$product"
done
OUT="$("$REPO/Scripts/swift-6.4" build --package-path "$PACKAGE" -c debug --show-bin-path)"
cp -f "$OUT/rv-macvm" "$BIN/rv-macvm"
cp -f "$OUT/rv-macvm-agent" "$BIN/rv-macvm-agent"
# Ad-hoc signatures: the host tool needs the virtualization entitlement.
codesign --force --sign - --entitlements "$PACKAGE/rv-microvm.entitlements" "$BIN/rv-macvm"
codesign --force --sign - "$BIN/rv-macvm-agent"
codesign -d --entitlements - "$BIN/rv-macvm" 2>/dev/null | grep -q com.apple.security.virtualization \
  || { printf 'macbox-spike: rv-macvm is missing the virtualization entitlement\n' >&2; exit 1; }
"$BIN/rv-macvm" spike --help >/dev/null
printf '@@ build ok commit=%s\n' "$(git -C "$REPO" rev-parse --short HEAD)" | tee "$RESULTS/build.log"
