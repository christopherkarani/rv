#!/bin/bash
# Boots one microsandbox box on this Mac, all inside this folder. Nothing is
# installed, no PATH or shell file changes, and nothing is written outside
# $ROOT and the folder `mb` beside it.
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"; cd "$ROOT" || exit 1
V=v0.8.7; B=microsandbox-darwin-aarch64.tar.gz
# A socket's path can be at most 104 bytes on a Mac, and msb puts its sockets
# some 60 below this folder: so it stands beside $ROOT under a short name.
MSB_HOME="$(dirname "$ROOT")/mb"; export MSB_HOME
mkdir -p "$MSB_HOME" dl work out; chmod 700 "$MSB_HOME"
MSB="$ROOT/dl/msb"; IMG=docker.io/library/debian:12-slim
now(){ python3 -c 'import time;print(int(time.time()*1000))'; }
step(){ printf '\n== %s\n' "$*"; }
timed(){ local n="$1"; shift; local a; a=$(now); "$@"; local rc=$?; echo "-- $n: exit $rc, $(( $(now)-a )) ms"; }
step machine; sw_vers; uname -m; sysctl -n machdep.cpu.brand_string hw.memsize; df -h "$ROOT" | tail -1
step download
U=https://github.com/superradcompany/microsandbox/releases/download/$V
[ -f dl/$B ] || curl -fsSL "$U/$B" -o dl/$B; curl -fsSL "$U/checksums.sha256" -o dl/sums
( cd dl && grep -F "$B" sums | shasum -a 256 -c - ) || { echo "CHECKSUM DOES NOT MATCH, stopping"; exit 1; }
tar -xzf dl/$B -C dl; ls -la dl; mkdir -p "$MSB_HOME/lib"; cp dl/libkrunfw*.dylib "$MSB_HOME/lib/" 2>/dev/null
step signature; codesign -dvv --entitlements - "$MSB" 2>&1 | head -30; "$MSB" --version
step "first boot (pulls a small Debian image)"
echo "hello from the Mac" > work/hello.txt
timed first "$MSB" run --name rvb-1 --cpus 2 --memory 1024M --mount-dir "$ROOT/work:/work" --workdir /work $IMG -- sh -c 'uname -a; id; cat hello.txt; echo written-inside > from-box.txt; ls -la /work'
cat work/from-box.txt; "$MSB" rm --force rvb-1
step "second boot, five times"
for i in 1 2 3 4 5; do timed "boot $i" "$MSB" run --name rvb-s$i --cpus 2 --memory 1024M $IMG -- true; "$MSB" rm --force rvb-s$i >/dev/null 2>&1; done
step "named home volume keeps its files"
for i in 1 2; do "$MSB" run --name rvb-h$i --mount-named rvb-home:/home/rv $IMG -- sh -c 'echo run >> /home/rv/kept; cat /home/rv/kept'; "$MSB" rm --force rvb-h$i >/dev/null 2>&1; done
step "all traffic through our proxy"
RV_PROXY_PASSWORD=$(openssl rand -hex 16); export RV_PROXY_PASSWORD; PORT=47391
python3 connect_proxy.py $PORT out/proxy.log & P=$!; sleep 1
PX=(--net public --proxy "http://127.0.0.1:$PORT" --http-connect-username rv --http-connect-password-env RV_PROXY_PASSWORD)
GET='exec 3<>/dev/tcp/example.com/80 && printf "GET / HTTP/1.0\r\nHost: example.com\r\n\r\n" >&3 && head -1 <&3 || echo NO-CONNECTION'
timed "with proxy" "$MSB" run --name rvb-p1 "${PX[@]}" $IMG -- timeout 20 bash -c "$GET"; "$MSB" rm --force rvb-p1 >/dev/null 2>&1
cat out/proxy.log
step "proxy gone: must have no way out"
kill $P; wait $P 2>/dev/null
timed "without proxy" "$MSB" run --name rvb-p2 "${PX[@]}" $IMG -- timeout 20 bash -c "$GET"; "$MSB" rm --force rvb-p2 >/dev/null 2>&1
step "can the box reach this Mac or the local network?"
GW=$(route -n get default 2>/dev/null | awk '/gateway/{print $2}')
"$MSB" run --name rvb-l --net public $IMG -- timeout 25 bash -c "for h in $GW 127.0.0.1 169.254.169.254; do timeout 5 bash -c \"</dev/tcp/\$h/80\" 2>/dev/null && echo \"\$h REACHED\" || echo \"\$h no\"; done"; "$MSB" rm --force rvb-l >/dev/null 2>&1
step "what is left running"; "$MSB" ls 2>&1 | head; pgrep -fl "$ROOT" || echo nothing
step size; du -sh dl "$MSB_HOME"
