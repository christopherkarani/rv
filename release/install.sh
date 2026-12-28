#!/bin/sh
# Puts rv into ~/.rv, then has it set itself up:
#   curl -fsSL <address of a release>/install.sh | sh
#   sh install.sh <folder with the files of a release>
#
# Nothing on this computer changes before the files are checked: SHA256SUMS
# must carry the signature of rv's release key, and the download must be what
# SHA256SUMS says.
set -eu

# pack.sh writes the address and the version of the release here, and the key
# that can only add to the anonymous counts. Without one, nothing is counted.
from=
version=
posthog_key=
# The key that sign-sums.sh signs with.
release_ssh_allowed_signers="rv-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEMFYUW10a2NhO/jbObXtkUBeEVIEtZr41KYMiXExr8D"

# In a terminal every line stands one column away from the window's edge.
margin=''
[ ! -t 1 ] || margin=' '
bold='' grey='' green='' red='' amber='' plain=''
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
  esc=$(printf '\033')
  bold="${esc}[1m" grey="${esc}[90m" plain="${esc}[0m"
  green="${esc}[32m" red="${esc}[31m" amber="${esc}[33m"
fi

# The same rows as rv's own: a mark, a word, and what there is to say.
say() {
  case "$1" in ✓) tone=$green ;; ✕) tone=$red ;; *) tone=$amber ;; esac
  printf '%s%s%s%s %s%-15s%s %s%s%s\n' "$margin" "$tone" "$1" "$plain" "$bold" "$2" "$plain" "$grey" "$3" "$plain"
}
fail() {
  still
  say ✕ "$1" "$2" >&2
  echo "$margin  Nothing on this computer changed." >&2
  exit 1
}

# The first line, with its facts at the right edge, as rv's own screens have it.
header() {
  gap=2
  if [ -t 1 ]; then
    wide=$(stty size 2> /dev/null < /dev/tty | cut -d ' ' -f 2) || wide=
    case "$wide" in "" | *[!0-9]*) wide=80 ;; esac
    [ "$wide" -le 80 ] || wide=80
    long=$(printf '%s' "$1" | sed 's/·/x/g' | wc -c)
    gap=$((wide - ${#margin} - 12 - long))
    [ "$gap" -ge 2 ] || gap=2
  fi
  printf '%s%s◆ rv install%s%*s%s%s%s\n\n' "$margin" "$bold" "$plain" "$gap" '' "$grey" "$1" "$plain"
}

# A spinner while something takes time, for a person only.
spinner=
spin() {
  [ -n "$bold" ] || return 0
  (
    trap 'exit 0' TERM
    while :; do
      for frame in ⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏; do
        printf '\r%s%s %s%s%s' "$margin" "$frame" "$grey" "$1" "$plain"
        sleep 0.08
      done
    done
  ) &
  spinner=$!
}
still() {
  [ -n "$spinner" ] || return 0
  kill "$spinner" 2> /dev/null || :
  wait "$spinner" 2> /dev/null || :
  spinner=
  printf '\r\033[K'
}

# Where installs end, by a random id: that one started, and the step at which
# it stopped. Never a path, a name or a word of yours. ARCHITECTURE.md, section
# 20, says what rv itself sends. DO_NOT_TRACK=1 or RV_ANALYTICS=0 ends both.
id=
step=start
counts() {
  [ -n "$posthog_key" ] && [ "${DO_NOT_TRACK:-0}" = 0 ] || return 1
  case "${RV_ANALYTICS:-}" in 0 | [Ff][Aa][Ll][Ss][Ee] | [Oo][Ff][Ff] | [Nn][Oo]) return 1 ;; esac
  case "${CI:-}" in "" | 0 | false) ;; *) return 1 ;; esac
  # Somebody who has rv said no to it, or has a file that may say so.
  if [ -e "$HOME/.rv/config.json" ]; then
    ! tr -d ' \t\r\n' < "$HOME/.rv/config.json" | grep -q '"analytics":{[^}]*"enabled":false' || return 1
    [ -r "$HOME/.rv/config.json" ] || return 1
  fi
  id=$(sed -n 's/.*"id":"\([0-9a-f-]*\)".*/\1/p' "$HOME/.rv/analytics/state.json" 2> /dev/null) || id=
  [ -z "$id" ] || return 0
  id=$({ cat /proc/sys/kernel/random/uuid || uuidgen; } 2> /dev/null | tr A-Z a-z) || id=
  [ -n "$id" ] || return 1
  printf '%s  Anonymized analytics on · opt out: DO_NOT_TRACK=1%s\n\n' "$margin$grey" "$plain"
}
# count EVENT [MORE]: nobody waits for it, and it does not matter if it fails.
count() {
  [ -n "$id" ] || return 0
  case "$(uname -s)" in Darwin) os=macos release=$(sw_vers -productVersion 2> /dev/null || :) ;; *) os=linux release=$(uname -r) ;; esac
  about="\"distinct_id\":\"$id\",\"\$process_person_profile\":false,\"\$geoip_disable\":true,\"\$ip\":\"0.0.0.0\""
  about="$about,\"product\":\"rv\",\"rv_version\":\"$version\",\"os\":\"$os\",\"arch\":\"$(uname -m | sed 's/^arm64$/aarch64/')\""
  about="$about,\"macos_version\":\"$(printf %s "$release" | tr -c 'A-Za-z0-9._-' _ | cut -c 1-64)\"${2:-}"
  printf '{"api_key":"%s","batch":[{"event":"%s","properties":{%s}}]}' "$posthog_key" "$1" "$about" |
    curl -fsS -m 3 -H 'Content-Type: application/json' --data-binary @- \
      "${RV_POSTHOG_HOST:-https://us.i.posthog.com}/batch/" > /dev/null 2>&1 || :
}

# However it ends.
new='' root=''
ended() {
  still
  if [ -n "$new" ]; then
    rm -rf "$new"
    rmdir "$root/bin" "$root/lib" "$root" 2> /dev/null || :
  fi
  case "$1" in
    0) ;;
    130) count install_failed ",\"step\":\"$step\",\"exit_code\":130,\"result\":\"cancelled\"" ;;
    *) count install_failed ",\"step\":\"$step\",\"exit_code\":$1,\"result\":\"failed\"" ;;
  esac
}

get() {
  case "$from" in
    https://*) curl --proto '=https' --tlsv1.2 -fsSL "$from/$1" -o "$new/$1" ;;
    *) cp "$from/$1" "$new/$1" ;;
  esac 2> /dev/null || fail Download "$1 did not come from $from"
}

sha256() {
  if [ -x /usr/bin/shasum ]; then /usr/bin/shasum -a 256 "$1"; else /usr/bin/sha256sum "$1"; fi |
    cut -d ' ' -f 1
}

main() {
  from=${1:-$from}
  [ -n "$from" ] && [ -n "$version" ] || fail Download "this is not the install.sh of a release"

  case "$(uname -s) $(uname -m)" in
    "Darwin arm64") name=macos-arm64 computer="macOS · Apple Silicon" ;;
    "Linux x86_64") name=linux-x86_64 computer="Linux · x86_64" ;;
    "Linux aarch64") name=linux-arm64 computer="Linux · arm64" ;;
    *) name='' computer=$(uname -sm) ;;
  esac
  header "$version · $computer"
  trap 'ended $?' EXIT
  trap 'exit 130' INT TERM
  if counts; then count install_started & else id=''; fi

  step=computer
  [ -n "$name" ] || fail Computer "rv runs on Macs with Apple Silicon and on Linux, not on $computer"
  step=ssh_keygen
  # By its full path: one that comes earlier on the PATH must not decide.
  [ -x /usr/bin/ssh-keygen ] ||
    fail Signature "checking it takes ssh-keygen; install openssh-client first"
  step=older_rv
  # rv was another program under the same name before, with a daemon. Both
  # would guard, from the same places.
  if [ -e "$HOME/.local/bin/rvd" ] || [ -e "$HOME/.local/bin/rv-cli" ]; then
    fail Command "an older rv is on this computer; take it off first with  rv uninstall"
  fi
  step=folder
  root=$HOME/.rv
  umask 077
  mkdir -p "$root/bin" "$root/lib"
  # In the same folder, so that each file takes its place in one step.
  new=$(mktemp -d "$root/.new-XXXXXX")

  step=download
  package=rv-$version-$name.tar.gz
  spin "Getting rv $version"
  get SHA256SUMS
  get SHA256SUMS.sig
  step=signature
  printf '%s\n' "$release_ssh_allowed_signers" > "$new/signers"
  /usr/bin/ssh-keygen -Y verify -f "$new/signers" -I rv-release -n rv-release \
    -s "$new/SHA256SUMS.sig" < "$new/SHA256SUMS" > /dev/null 2>&1 ||
    fail Signature "SHA256SUMS was not signed by rv's release key"
  wanted=$(sed -n "s/^\([0-9a-f]\{64\}\)  $package\$/\1/p" "$new/SHA256SUMS")
  [ -n "$wanted" ] || fail Download "this release has nothing for $name"
  step=download
  get "$package"
  step=checksum
  [ "$(sha256 "$new/$package")" = "$wanted" ] ||
    fail Download "$package is not the file that rv's release key signed"

  step=unpack
  tar -xzf "$new/$package" -C "$new" bin/rv lib/rv-linux ||
    fail Download "$package cannot be unpacked"
  step=start_rv
  runs=$("$new/bin/rv" --version 2> /dev/null) || fail Download "this rv does not run on this computer"
  [ "${runs##* }" = "$version" ] || fail Download "$package holds another version"

  step=put_in
  # What is there already stays beside it, for `rv upgrade --undo`.
  had=$([ -f "$root/lib/rv-linux" ] && "$root/bin/rv" --version 2> /dev/null) && had=${had##* } || had=
  case "$had" in
    "" | "$version" | *[!0-9A-Za-z.-]*) had= ;;
    *)
      mkdir -p "$root/before/$had/bin" "$root/before/$had/lib"
      ln -f "$root/bin/rv" "$root/before/$had/bin/rv"
      ln -f "$root/lib/rv-linux" "$root/before/$had/lib/rv-linux"
      ;;
  esac
  mv -f "$new/lib/rv-linux" "$root/lib/rv-linux"
  mv -f "$new/bin/rv" "$root/bin/rv"
  still
  say ✓ rv "$version${had:+, in place of $had} · signed by rv's release key"

  link=$HOME/.local/bin/rv
  (umask 022 && mkdir -p "$HOME/.local/bin")
  if [ -L "$link" ] || [ ! -e "$link" ]; then
    ln -sf "$root/bin/rv" "$link"
  else
    say ◐ Command "another program called rv is in ~/.local/bin · it stays; rv is ~/.rv/bin/rv"
  fi
  echo
  step=setup
  # With the same id, its `install` says that this one came through.
  RV_ANALYTICS_ID=$id "$root/bin/rv" setup --installed
}

# On the last line: half a download does nothing.
main "$@"
