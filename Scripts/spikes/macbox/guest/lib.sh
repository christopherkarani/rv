# guest/lib.sh — sourced by every script that runs inside the spike guest.
# The host passes RVSPIKE (the shared folder). Results are `@@ row` lines.
: "${RVSPIKE:?RVSPIKE is not set}"
G="$RVSPIKE/guest"
PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:$PATH"

# Root in the spike guest: passwordless sudo, or the kept password.
asroot() {
  if ! sudo -n true 2>/dev/null; then
    { cat "$RVSPIKE/secret/password"; echo; } | sudo -S -p '' -v 2>/dev/null
  fi
  sudo -n "$@"
}

# row SPIKE NAME PASS|FAIL|INFO [detail...]
row() {
  _s="$1"; _n="$2"; _r="$3"; shift 3
  printf '@@ row spike=%s label=%s name=%s result=%s detail="%s"\n' "$_s" "${LABEL:-none}" "$_n" "$_r" "$(printf '%s' "$*" | tr '\n"' ' .' | cut -c1-300)"
}

# with_timeout SECONDS command...   (macOS has no timeout(1))
with_timeout() {
  _t="$1"; shift
  "$@" &
  _pid=$!
  ( sleep "$_t"; kill -TERM "$_pid" 2>/dev/null; sleep 2; kill -KILL "$_pid" 2>/dev/null ) >/dev/null 2>&1 &
  _watch=$!
  wait "$_pid"; _rc=$?
  kill "$_watch" 2>/dev/null
  return "$_rc"
}

# check SPIKE NAME TIMEOUT command...: PASS when the command exits 0.
check() {
  _spike="$1"; _name="$2"; _limit="$3"; shift 3
  _start=$(date +%s)
  _out="$(with_timeout "$_limit" "$@" 2>&1)"; _status=$?
  _took=$(( $(date +%s) - _start ))
  if [ "$_status" = 0 ]; then row "$_spike" "$_name" PASS "${_took}s $(printf '%s' "$_out" | tail -1)"
  else row "$_spike" "$_name" FAIL "exit=$_status ${_took}s $(printf '%s' "$_out" | tail -2)"; fi
  return "$_status"
}

# timed SPIKE NAME command...: runs in the foreground, output visible, time recorded.
timed() {
  _spike="$1"; _name="$2"; shift 2
  _start=$(date +%s)
  "$@"; _status=$?
  row "$_spike" "$_name" "$([ "$_status" = 0 ] && echo PASS || echo FAIL)" "exit=$_status seconds=$(( $(date +%s) - _start ))"
  return "$_status"
}

# mount_share TAG: a read-only extra share at /Volumes/TAG.
mount_share() {
  mount | grep -q " on /Volumes/$1 " && return 0
  asroot mkdir -p "/Volumes/$1"
  asroot /sbin/mount_virtiofs -r "$1" "/Volumes/$1"
}

first_iphone() {
  xcrun simctl list devices available 2>/dev/null | awk '/iPhone/ { if (match($0, /[0-9A-F-]{36}/)) { print substr($0, RSTART, RLENGTH); exit } }'
}
