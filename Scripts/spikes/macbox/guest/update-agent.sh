#!/bin/sh
# guest/update-agent.sh — replace the guest agent with $RVSPIKE/bin-agent/rv-macvm-agent
# without rebuilding the image. The session that runs this ends when the agent restarts.
. "$RVSPIKE/guest/lib.sh"
new="$RVSPIKE/bin-agent/rv-macvm-agent"
[ -x "$new" ] || { echo "no agent at $new"; exit 1; }
asroot install -o root -g wheel -m 755 "$new" /usr/local/libexec/rv-macvm-agent.new
asroot mv -f /usr/local/libexec/rv-macvm-agent.new /usr/local/libexec/rv-macvm-agent
echo "@@ row spike=kit label=agent name=agent-updated result=INFO detail=\"$(shasum -a 256 /usr/local/libexec/rv-macvm-agent | cut -c1-16)\""
( sleep 1; asroot launchctl kickstart -k system/dev.rv.macvm-agent ) >/dev/null 2>&1 &
