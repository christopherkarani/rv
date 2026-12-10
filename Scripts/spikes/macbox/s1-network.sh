#!/usr/bin/env bash
# Scripts/spikes/macbox/s1-network.sh — spike S1: what gets out of a guest
# with no network card. 30 to 45 minutes. Needs S2 part 1 (Xcode in the guest).
# Proves which of three designs piece 0.12 must build:
#   m1 passes everywhere  -> proxy variables are enough
#   m2 needed             -> the agent must also set the system proxy (plus a
#                            no-password shim in front of rv's proxy)
#   m3 or m4 needed       -> the guest also needs a pretend network interface
#   nothing passes        -> a real network card that only rv can see (Q6)
# The proxy log (results/proxy-*.log) is the ground truth: a probe only counts
# if its request shows up there.
set -euo pipefail
. "$(dirname "$0")/env.sh"
. "$SPIKE_KIT/lib.sh"
P="http://127.0.0.1:$PROXY_PORT"
probe="/bin/sh \$RVSPIKE/guest/s1-probe.sh"
mode="/bin/sh \$RVSPIKE/guest/s1-mode.sh"
proxy_env() {
  for name in HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy; do printf 'env %s=%s\n' "$name" "$1"; done
  printf 'env NO_PROXY=127.0.0.1,localhost\nenv no_proxy=127.0.0.1,localhost\n'
}

start_proxy s1
vm s1-network --relay-port "$PROXY_PORT" <<CMDS
note S1: no network card; rv's proxy stand-in is at guest 127.0.0.1:$PROXY_PORT
exec $mode plain $PROXY_PORT
exec $probe m0-nothing $PROXY_PORT
$(proxy_env "$P")
exec $probe m1-env $PROXY_PORT
exec $mode sysproxy $PROXY_PORT
exec $probe m2-env+sysproxy $PROXY_PORT
exec $mode fakeif $PROXY_PORT
exec $probe m3-env+fakeif $PROXY_PORT
exec $mode both $PROXY_PORT
exec $probe m4-env+fakeif+sysproxy $PROXY_PORT
exec $mode plain $PROXY_PORT
CMDS
stop_proxy

# rv's real proxy wants a per-run credential: which tools send it?
start_proxy s1-auth --require-auth rv:spike
vm s1-network-auth --relay-port "$PROXY_PORT" <<CMDS
note S1: the proxy now requires the credential rv:spike
$(proxy_env "http://rv:spike@127.0.0.1:$PROXY_PORT")
exec $mode both $PROXY_PORT
exec $probe m5-auth+env+fakeif+sysproxy $PROXY_PORT
exec $mode plain $PROXY_PORT
CMDS
stop_proxy

# Control: the same probes with a real (NAT) network card and no proxy, to
# show a FAIL above is the missing card and not a broken probe.
vm s1-control-nat --nat <<CMDS
note S1 control: NAT network card, no proxy
exec $mode plain $PROXY_PORT
sleep 10
exec $probe c-nat $PROXY_PORT
CMDS
summary
printf '\nS1 table:\n'
grep -h 'spike=S1' "$RESULTS"/s1-*.log | sed -E 's/@@ row spike=S1 label=([^ ]+) name=([^ ]+) result=([^ ]+).*/\1 \2 \3/' | sort | column -t
