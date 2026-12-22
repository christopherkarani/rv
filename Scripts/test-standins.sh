#!/usr/bin/env bash
# Scripts/test-standins.sh: the harness side of RV_TEST_STANDINS
# (docs/security/test-owner-presence.md). It works only on the pasteboard
# and Keychain items named rv.test.<label>, never on the owner's own.
#
#   check RV            fails unless this rv binary has the stand-ins
#   copy LABEL TEXT     puts a made-up key on the test pasteboard
#   show LABEL          prints what is on the test pasteboard
#   clean LABEL         empties it and deletes the run's Keychain items
# Compatible with macOS /bin/bash 3.2.
set -euo pipefail

usage() { printf 'usage: %s check RV | copy LABEL TEXT | show LABEL | clean LABEL\n' "$0" >&2; exit 2; }

board() {
  /usr/bin/osascript -l JavaScript - "$@" <<'JS'
ObjC.import("AppKit");
function run(argv) {
  const board = $.NSPasteboard.pasteboardWithName("rv.test." + argv[1]);
  const text = "public.utf8-plain-text";
  if (argv[0] === "show") return ObjC.unwrap(board.stringForType(text)) || "";
  board.clearContents;
  if (argv[0] === "copy") board.setStringForType($(argv[2]), text);
  return "";
}
JS
}

[[ $# -ge 2 ]] || usage
if [[ "$1" != check && ! "$2" =~ ^[a-z0-9-]{1,32}$ ]]; then
  printf 'test-standins: a label is 1 to 32 of a-z, 0-9 and -\n' >&2
  exit 2
fi
case "$1" in
  check)
    if ! LC_ALL=C grep -a -q -F -- RV_TEST_STANDINS "$2"; then
      printf 'test-standins: %s has no stand-ins and would use the real clipboard. Build with RV_TEST_OWNER_PRESENCE=1.\n' "$2" >&2
      exit 1
    fi
    ;;
  copy) [[ $# -eq 3 ]] || usage; board copy "$2" "$3" ;;
  show) board show "$2" ;;
  clean)
    board clean "$2"
    while /usr/bin/security delete-generic-password -s "rv.test.$2.rv.secrets" >/dev/null 2>&1; do :; done
    ;;
  *) usage ;;
esac
