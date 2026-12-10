#!/bin/sh
# guest/autologin.sh on|off — takes effect at the next boot.
. "$RVSPIKE/guest/lib.sh"
case "$1" in
  off) asroot sysadminctl -autologin off ;;
  on) asroot sysadminctl -autologin set -userName rv -password "$(cat "$RVSPIKE/secret/password")" ;;
esac
row S4 autologin-set INFO "$1: $(asroot sysadminctl -autologin status 2>&1 | tail -1)"
