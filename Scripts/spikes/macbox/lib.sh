# Scripts/spikes/macbox/lib.sh — helpers for the spike drivers. Source after env.sh.

step() { printf '\n== %s\n' "$*"; }

# Copies the guest scripts and the image's password into the shared folder.
sync_guest() {
  mkdir -p "$WS/guest" "$WS/secret" "$RESULTS"
  cp -f "$SPIKE_KIT"/guest/* "$WS/guest/"
  if [ -f "$SPIKE_ROOT/spike/password" ]; then
    cp -f "$SPIKE_ROOT/spike/password" "$WS/secret/password"
    chmod 600 "$WS/secret/password"
  fi
}

# vm NAME [rv-macvm spike flags...]   (commands on stdin)
# Boots the lasting VM, runs the commands, shuts it down, keeps the log.
vm() {
  local name="$1"
  shift
  sync_guest
  "$BIN/rv-macvm" spike --root "$SPIKE_ROOT" --image "$IMAGE" --workspace "$WS" "$@" 2>&1 | tee "$RESULTS/$name.log"
}

# checkpoint save|load NAME: a free copy of the lasting VM (it must be shut down).
checkpoint() {
  local from to
  if [ "$1" = save ]; then
    from="$SPIKE_ROOT/spike/vm-main"; to="$SPIKE_ROOT/spike/checkpoint-$2"
  else
    from="$SPIKE_ROOT/spike/checkpoint-$2"; to="$SPIKE_ROOT/spike/vm-main"
  fi
  [ -f "$from/disk.img" ] || { printf 'checkpoint: nothing at %s\n' "$from" >&2; return 1; }
  mkdir -p "$to"
  for f in disk.img aux.img machine-id mac-address; do
    [ -f "$from/$f" ] || continue
    rm -f "$to/$f"
    cp -c "$from/$f" "$to/$f"
  done
  printf '@@ checkpoint %s %s\n' "$1" "$2" | tee -a "$RESULTS/checkpoints.log"
}

PROXY_PID=""
# start_proxy NAME [--require-auth user:pass]
start_proxy() {
  local name="$1"
  shift
  stop_proxy
  python3 "$SPIKE_KIT/proxy.py" --port "$PROXY_PORT" --log "$RESULTS/proxy-$name.log" "$@" &
  PROXY_PID=$!
  sleep 1
  kill -0 "$PROXY_PID" 2>/dev/null || { printf 'macbox-spike: the proxy did not start (is port %s taken?)\n' "$PROXY_PORT" >&2; return 1; }
}
stop_proxy() {
  if [ -n "$PROXY_PID" ]; then kill "$PROXY_PID" 2>/dev/null || true; PROXY_PID=""; fi
}
trap stop_proxy EXIT

# Every result line of every run so far, in one file.
summary() {
  grep -h '^@@' "$RESULTS"/*.log 2>/dev/null > "$RESULTS/summary.txt" || true
  printf 'summary: %s (%s lines)\n' "$RESULTS/summary.txt" "$(wc -l < "$RESULTS/summary.txt" | tr -d ' ')"
}
