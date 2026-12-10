#!/usr/bin/env bash
# Scripts/spikes/macbox/02-prepare.sh — build the spike's macOS image, unattended.
# Downloads Apple's restore image (about 20 GB, deleted afterwards), installs
# macOS into $SPIKE_ROOT/images/spike (about 30 GB), creates the guest user,
# installs this branch's guest agent. 45 to 75 minutes, mostly download.
#
# Best run by you in Terminal: the one setup step that uses the network card
# may show a "local network" prompt, which only you can answer.
#
#   Scripts/spikes/macbox/02-prepare.sh [/path/to/UniversalMac_27.x_Restore.ipsw]
#
# The spike image differs from an rv image in three ways, on purpose:
# its user logs in automatically, has passwordless sudo, and its password is
# kept in $SPIKE_ROOT/spike/password. It has no network card after setup.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
[ -x "$BIN/rv-macvm" ] || { printf 'run 01-build.sh first\n' >&2; exit 1; }
mkdir -p "$SPIKE_ROOT/spike" "$RESULTS"
args=(prepare --root "$SPIKE_ROOT" --image "$IMAGE" --disk-gib 120)
[ $# -ge 1 ] && args+=(--ipsw "$1")
[ -d "$SPIKE_ROOT/images/$IMAGE" ] && args+=(--replace)
start=$(date +%s)
set +e
RV_SPIKE=1 RV_SPIKE_AUTOLOGIN=1 RV_SPIKE_PASSWORD_FILE="$SPIKE_ROOT/spike/password" \
  caffeinate -dims "$BIN/rv-macvm" "${args[@]}" 2>&1 | tee "$RESULTS/prepare.log"
status=${PIPESTATUS[0]}
set -e
printf '@@ prepare status=%s seconds=%s image_on_disk_gb=%s\n' "$status" "$(( $(date +%s) - start ))" \
  "$(du -sg "$SPIKE_ROOT/images/$IMAGE" 2>/dev/null | cut -f1)" | tee -a "$RESULTS/prepare.log"
exit "$status"
