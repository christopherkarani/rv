#!/usr/bin/env bash
# Scripts/spikes/macbox/s2a-xcode.sh — spike S2, part 1: put Xcode and the
# iOS Simulator runtime into the lasting spike VM. 30 to 45 minutes, unattended.
# Proves: the golden image can be built from the host's own Xcode with no
# download and no click. Records: copy time, first-launch time, runtime install
# time, guest disk used. Ends with a clean shutdown and the checkpoint "xcode".
#   SPIKE_XCODE_APP=/Applications/Xcode.app   (default: the selected Xcode)
#   SPIKE_SIM_IMAGE=/path/to/runtime.dmg      (default: newest iOS runtime simctl lists)
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
dev="$(xcode-select -p)"
XCODE_APP="${SPIKE_XCODE_APP:-${dev%/Contents/Developer}}"
[ -d "$XCODE_APP/Contents/Developer" ] || { printf 'no Xcode at %s\n' "$XCODE_APP" >&2; exit 1; }
SIM_IMAGE="${SPIKE_SIM_IMAGE:-$(xcrun simctl runtime list -j 2>/dev/null | python3 -c '
import json,sys
best=None
for r in json.load(sys.stdin).values():
    if "iphonesimulator" not in r.get("platformIdentifier","").lower(): continue
    path=r.get("path") or ""
    key=[int(x) for x in r.get("version","0").split(".") if x.isdigit()]
    if path and (best is None or key>best[0]): best=(key,path)
print(best[1] if best else "")' 2>/dev/null || true)}"
mkdir -p "$WS/secret"
shares=(--share "rvxcode=$XCODE_APP:ro")
if [ -n "$SIM_IMAGE" ] && [ -e "$SIM_IMAGE" ]; then
  shares+=(--share "rvsim=$(dirname "$SIM_IMAGE"):ro")
  basename "$SIM_IMAGE" > "$WS/secret/sim-image"
  printf 'Simulator runtime image: %s\n' "$SIM_IMAGE"
else
  rm -f "$WS/secret/sim-image"
  printf 'No iOS Simulator runtime image found on this Mac (set SPIKE_SIM_IMAGE); S2 will report it.\n'
fi
vm s2a-xcode "${shares[@]}" <<CMDS
note S2 part 1: Xcode $(xcodebuild -version | tr '\n' ' ') from $XCODE_APP
exec /bin/sh \$RVSPIKE/guest/s2-install-xcode.sh
CMDS
checkpoint save xcode
summary
