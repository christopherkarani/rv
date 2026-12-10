#!/usr/bin/env bash
# Scripts/spikes/macbox/s3-save-restore.sh — spike S3: save, restore and what
# a snapshot costs. 60 to 90 minutes. Needs S2 part 1 (the "xcode" checkpoint).
# Proves, in order:
#   A  which device sets Apple lets us save (today's USB set is expected to be refused)
#   B  what today's device set says when asked to save
#   C  with the safe set at 8 GB and real work running (a build loop, a
#      booted Simulator): seconds and bytes per snapshot, five in a row;
#      whether an open session survives a pause; 1 GB of output intact
#   D  warm start: restore time to a usable agent; what survived (processes,
#      clock, shared folder, proxy relay); whether one state restores twice;
#      rewind to an older snapshot
#   E  the same cost at 6 GB and 12 GB of guest memory
# Decides pieces 0.7, 1.2, 1.3 and question Q5 (p50 over 5 s or 6 GB per turn
# means memory snapshots only for the newest turns).
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
P="http://127.0.0.1:$PROXY_PORT"
load="/bin/sh \$RVSPIKE/guest/s3-load.sh"
prune() { rm -rf "$SPIKE_ROOT/spike/snap-main"; }
proxy_env() { for name in HTTPS_PROXY HTTP_PROXY https_proxy http_proxy; do printf 'env %s=%s\n' "$name" "$P"; done; }
sync_guest

step "A: which device sets can be saved"
{
  "$BIN/rv-macvm" spike --root "$SPIKE_ROOT" --image "$IMAGE" --workspace "$WS" --validate-only
  "$BIN/rv-macvm" spike --root "$SPIKE_ROOT" --image "$IMAGE" --workspace "$WS" --validate-only --nat
} 2>&1 | tee "$RESULTS/s3-a-validate.log"

step "B: today's device set"
vm s3-b-today-devices --usb-input --entropy <<CMDS
note S3 B: USB keyboard, USB pointer and entropy device, as rv-macvm run boots today
save today-devices
CMDS
prune

step "C: 8 GB, safe device set, snapshots under load"
start_proxy s3
vm s3-c-8g --relay-port "$PROXY_PORT" <<CMDS
note S3 C: 8 GB guest, Mac keyboard and trackpad, no entropy device
$(proxy_env)
exec $load start
sleep 60
exec $load status {now}
note a session held open across the saves; its output goes to vm-main/bg-1.log
bg while :; do date +%s; sleep 1; done
save c1
exec $load status {now}
sleep 20
save c2
sleep 20
save c3
sleep 20
save c4
sleep 20
save c5
exec $load status {now}
note 1 GB of output through the agent connection, checked by hash
exec dd if=/dev/urandom of=/Users/rv/spike/s3/big bs=1m count=1024 2>/dev/null; shasum -a 256 /Users/rv/spike/s3/big
exechash cat /Users/rv/spike/s3/big
exec rm -f /Users/rv/spike/s3/big
suspend warm
CMDS

step "D: warm start, restore twice, rewind"
vm s3-d-restore --restore-from warm --relay-port "$PROXY_PORT" <<CMDS
note S3 D: first restore of "warm"
$(proxy_env)
exec $load status {now}
stop
CMDS
vm s3-d-restore-again --restore-from warm --relay-port "$PROXY_PORT" <<CMDS
note S3 D: second restore of the same saved state
$(proxy_env)
exec $load status {now}
stop
CMDS
vm s3-d-rewind --restore-from c2 --relay-port "$PROXY_PORT" <<CMDS
note S3 D: rewind to the older snapshot c2
$(proxy_env)
exec $load status {now}
stop
CMDS
stop_proxy
printf '@@ row spike=S3 label=disk name=snapshots-on-disk result=INFO detail="%s"\n' \
  "$(du -sg "$SPIKE_ROOT/spike/snap-main" | cut -f1) GB for 6 snapshots at 8 GB" | tee -a "$RESULTS/s3-d-rewind.log"
prune
checkpoint load xcode

step "E: other memory sizes"
host_gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))
for mib in 6144 12288; do
  if [ "$mib" = 12288 ] && [ "$host_gb" -lt 24 ]; then
    printf '@@ note S3 E: 12 GB guest skipped on a %s GB host\n' "$host_gb" | tee "$RESULTS/s3-e-12288.log"
    continue
  fi
  vm "s3-e-$mib" --memory-mib "$mib" <<CMDS
note S3 E: $mib MiB guest
exec $load start
sleep 90
exec $load status {now}
save m1
sleep 20
save m2
sleep 20
save m3
suspend warm
CMDS
  vm "s3-e-$mib-restore" --restore-from warm <<CMDS
exec $load status {now}
stop
CMDS
  prune
  checkpoint load xcode
done
summary
printf '\nS3 saves:\n'
grep -h '^@@ \(save\|suspend\|restore\|agent-ready\|validate\|exechash\)' "$RESULTS"/s3-*.log
