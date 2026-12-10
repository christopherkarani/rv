#!/usr/bin/env bash
# Scripts/spikes/macbox/00-preflight.sh — READ ONLY. Changes nothing on this Mac.
# Prints what the spikes need and whether this Mac has it.
#   SPIKE_ROOT=/Volumes/SSD/rv-macbox-spike Scripts/spikes/macbox/00-preflight.sh
# SPIKE_ROOT may be unset: the script then only lists candidate volumes.
set -u
ok=1
say() { printf '%-22s %s\n' "$1" "$2"; }
bad() { printf '%-22s %s   <-- %s\n' "$1" "$2" "$3"; ok=0; }

arch="$(uname -m)"; os="$(sw_vers -productVersion 2>/dev/null)"; os_major="${os%%.*}"
[ "$arch" = arm64 ] && say "chip" "$arch" || bad "chip" "$arch" "Apple silicon is required"
if [ "${os_major:-0}" -ge 27 ] 2>/dev/null; then say "macOS" "$os"; else bad "macOS" "$os" "macOS 27 is required (unattended guest setup)"; fi
mem_gb=$(( $(sysctl -n hw.memsize) / 1073741824 )); cpus="$(sysctl -n hw.ncpu)"
say "memory / cpus" "${mem_gb} GB / ${cpus}"
[ "$mem_gb" -ge 16 ] || bad "memory" "${mem_gb} GB" "the guest takes 8 GB; 16 GB or more on the host"
[ "$mem_gb" -ge 24 ] || say "note" "the 12 GB snapshot run in S3 is skipped below 24 GB"

dev="$(xcode-select -p 2>/dev/null)"; xcode_app="${dev%/Contents/Developer}"
sdk="$(xcrun --show-sdk-version 2>/dev/null)"; sdk_major="${sdk%%.*}"
say "Xcode" "$(xcodebuild -version 2>/dev/null | tr '\n' ' ') at ${xcode_app:-none}"
if [ "${sdk_major:-0}" -ge 27 ] 2>/dev/null; then say "macOS SDK" "$sdk"; else bad "macOS SDK" "${sdk:-none}" "the macOS 27 SDK (Xcode 27) is required to build rv-macvm prepare"; fi
[ -d "$xcode_app" ] && say "Xcode.app size" "$(du -sg "$xcode_app" 2>/dev/null | cut -f1) GB (copied into the guest in S2)"
say "swift" "$(swift --version 2>/dev/null | head -1)"
say "python3" "$(python3 --version 2>&1)"

printf '\nSimulator runtimes on this Mac (S2 copies the iOS one into the guest):\n'
xcrun simctl runtime list 2>/dev/null | sed 's/^/  /' || printf '  (simctl runtime list failed)\n'
printf 'Runtime image files:\n'
xcrun simctl runtime list -j 2>/dev/null | python3 -c '
import json,sys
try:
    data=json.load(sys.stdin)
except Exception as e:
    print("  (could not read the list:",e,")"); sys.exit(0)
for key,r in data.items():
    print("  %s %s  path=%s  size=%s" % (r.get("platformIdentifier","?"), r.get("version","?"), r.get("path", r.get("mountPath","?")), r.get("sizeBytes","?")))
' 2>/dev/null

printf '\nVolumes (the spikes need about 110 GB free on ONE APFS volume):\n'
df -g / /Volumes/* 2>/dev/null | awk 'NR==1 || $1 ~ /^\/dev/ {printf "  %s\n", $0}'
if [ -n "${SPIKE_ROOT:-}" ]; then
  probe="$SPIKE_ROOT"; while [ ! -d "$probe" ] && [ "$probe" != / ]; do probe="$(dirname "$probe")"; done
  fs="$(diskutil info "$(df "$probe" | awk 'NR==2{print $1}')" 2>/dev/null | awk -F': *' '/File System Personality/{print $2}')"
  free="$(df -g "$probe" | awk 'NR==2{print $4}')"
  case "$fs" in *APFS*) say "SPIKE_ROOT volume" "$fs" ;; *) bad "SPIKE_ROOT volume" "${fs:-unknown}" "must be APFS (copy-on-write clones)" ;; esac
  if [ "${free:-0}" -ge 110 ]; then say "SPIKE_ROOT free" "${free} GB"
  elif [ "${free:-0}" -ge 90 ]; then say "SPIKE_ROOT free" "${free} GB (tight: snapshots are pruned between runs)"
  else bad "SPIKE_ROOT free" "${free:-?} GB" "about 110 GB is needed, 90 at the least"; fi
  case "$SPIKE_ROOT" in *" "*) bad "SPIKE_ROOT path" "$SPIKE_ROOT" "must not contain spaces" ;; esac
else
  say "SPIKE_ROOT" "not set: pick a folder on one of the volumes above"
fi

printf '\nOther virtual machines running now (Apple allows two macOS guests at once):\n'
pgrep -lf 'com.apple.Virtualization.VirtualMachine|rv-macvm|rv-microvm' 2>/dev/null | sed 's/^/  /' || true
printf '\nInstalled rv (the spikes do not touch it): %s\n' "$(command -v rv 2>/dev/null || echo none)"
[ "$ok" = 1 ] && printf '\npreflight: ready\n' || printf '\npreflight: NOT ready, see the marked lines\n'
[ "$ok" = 1 ]
