#!/usr/bin/env bash
# Scripts/drop-stale-metal-plans.sh [build-dir] — Darwin only.
#
# SwiftPM saves the full path of Apple's `metal` compiler in its build
# plans. macOS mounts the Metal toolchain under a new random name
# (/var/run/com.apple.security.cryptexd/mnt/…MetalToolchain-<ver>.<random>)
# after a restart, and SwiftPM never looks the path up again, so a build
# folder planned before the restart fails on SwiftTerm's shaders:
# "unable to spawn process '…/metal' (No such file or directory)".
#
# When a saved plan names a `metal` that no longer exists, the plans are
# moved aside inside the build folder (nothing else in it is touched, and
# nothing is compiled again that SwiftPM can reuse); SwiftPM makes new
# ones. Only the newest set moved aside is kept.
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

[[ "$(uname -s)" == "Darwin" ]] || exit 0
build="${1:-.build}"
plans="$build/out/Intermediates.noindex/XCBuildData"
[[ -d "$plans" ]] || exit 0

stale=""
while IFS= read -r metal; do
  if [[ -n "$metal" && ! -e "$metal" ]]; then
    stale="$metal"
    break
  fi
done < <(find "$plans" -name manifest.json -type f -exec \
  grep -hoE '/var/run/com\.apple\.security\.cryptexd/mnt/[^"[:space:]]*/usr/bin/metal' {} + 2>/dev/null \
  | sort -u)
[[ -n "$stale" ]] || exit 0

for old in "$build"/stale-buildplans-*; do
  [[ -d "$old" ]] && rm -rf "$old"
done
aside="$build/stale-buildplans-$(date +%Y%m%d%H%M%S)"
mv "$plans" "$aside"
printf 'swift-6.4: build plans named a Metal toolchain that is gone (%s); moved them to %s\n' \
  "$stale" "$aside" >&2
