#!/bin/sh
# guest/s3-load.sh start|status [HOST_EPOCH] — work that keeps running while
# the VM is saved, cloned and restored (spike S3).
. "$RVSPIKE/guest/lib.sh"
LABEL="${LABEL:-s3}"
WORK=/Users/rv/spike/s3; mkdir -p "$WORK"
case "$1" in
  start)
    [ -x "$WORK/detach" ] || xcrun clang -O2 -o "$WORK/detach" "$G/detach.c" || exit 1
    : > "$WORK/tick.log"
    # A clock tick every second: gaps show how long the guest was stopped.
    "$WORK/detach" sh -c "while :; do date +%s >> $WORK/tick.log; sleep 1; done"
    # A build that never ends: real memory and disk churn.
    sh "$G/mkfixture.sh" app "$WORK/app" >/dev/null
    "$WORK/detach" sh -c "cd $WORK/app && while :; do rm -rf .build; swift build >> $WORK/build.log 2>&1; echo built >> $WORK/builds.log; done"
    open -a Simulator >/dev/null 2>&1
    udid="$(first_iphone)"
    [ -n "$udid" ] && { xcrun simctl boot "$udid" 2>/dev/null; xcrun simctl bootstatus "$udid" -b >/dev/null 2>&1; }
    row S3 load-started INFO "ticks, a build loop, Simulator ${udid:-none}"
    ;;
  status)
    now=$(date +%s)
    row S3 clock INFO "guest=$now host=${2:-unknown} skew=$([ -n "${2:-}" ] && echo $(( now - $2 )) || echo '?')"
    row S3 ticks INFO "count=$(wc -l < "$WORK/tick.log" | tr -d ' ') last_age=$(( now - $(tail -1 "$WORK/tick.log") ))s largest_gaps=$(awk 'NR>1 && $1-p>1 {print $1-p} {p=$1}' "$WORK/tick.log" | sort -n | tail -5 | tr '\n' ',')"
    check S3 ticker-alive 10 pgrep -f "tick.log"
    check S3 build-loop-alive 10 pgrep -f "builds.log"
    row S3 builds INFO "finished=$(wc -l < "$WORK/builds.log" 2>/dev/null | tr -d ' ')"
    check S3 simulator-alive 10 pgrep -x Simulator
    check S3 simulator-booted 30 sh -c 'xcrun simctl list devices booted | grep -q Booted'
    check S3 share-read 10 test -r "$G/lib.sh"
    check S3 share-write 10 sh -c "date > $RVSPIKE/s3-share-write.txt"
    if [ -n "${HTTPS_PROXY:-}" ]; then check S3 relay-through-proxy 45 curl -sS -o /dev/null --max-time 30 https://example.com/; fi
    row S3 memory INFO "$(vm_stat | awk '/Pages (free|active|wired)/{printf "%s%s ", $1$2, $NF}') swap=$(sysctl -n vm.swapusage | tr -s ' ')"
    ;;
esac
