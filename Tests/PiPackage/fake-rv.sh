#!/bin/sh
# Fake rv for the Pi package tests. FAKE_RV_DIR records argv and hook
# stdin; FAKE_RV_MODE picks the answer.
dir="${FAKE_RV_DIR:?FAKE_RV_DIR is required}"
printf '%s\n' "$*" >> "$dir/argv"
if [ "$1" = "hook" ]; then
  cat > "$dir/stdin"
fi
case "${FAKE_RV_MODE:-allow}" in
  allow) exit 0 ;;
  deny)
    printf '%s' '{"decision":"deny","reason":"Blocked git reset --hard (core.git/reset-hard). Run it in Terminal.","rule":"core.git/reset-hard","next":"Run it in Terminal."}'
    exit 1 ;;
  ask)
    printf '%s\n' '{"decision":"ask","reason":"rv: deletes branch old, which has commits nowhere else"}'
    exit 0 ;;
  badjson) printf 'not-json'; exit 0 ;;
  unknown) printf '%s' '{"decision":"maybe"}'; exit 0 ;;
  allowjson) printf '%s' '{"decision":"allow"}'; exit 0 ;;
  crash) exit 3 ;;
  sleep) sleep 5; exit 0 ;;
  output) echo "rv says: $*"; exit 0 ;;
  fail) echo "rv undo needs a terminal" >&2; exit 2 ;;
  *) exit 70 ;;
esac
