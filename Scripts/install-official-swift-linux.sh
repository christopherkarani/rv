#!/usr/bin/env bash
# Scripts/install-official-swift-linux.sh — official Swift Linux tarball only.
# Never apt-get install swift / swiftlang. Pin is .swift-version.
# Writes $HOME/.local/share/swift and $HOME/.cache/swift (not the repo).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PIN_FILE="$ROOT/.swift-version"
PRINT_BIN=0

usage() {
  cat <<'EOF'
Usage: Scripts/install-official-swift-linux.sh [--print-bin]

  Install the official Swift RELEASE tarball from download.swift.org for this
  Linux distro/arch. Refuses apt swift. Pin is .swift-version.

  --print-bin   Print the toolchain usr/bin directory on stdout (CI PATH).
                Status, URL, and errors go to stderr.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --print-bin)
      PRINT_BIN=1
      shift
      ;;
    *)
      printf "install-official-swift-linux: unknown option %s\n" "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

log() { printf "install-official-swift-linux: %s\n" "$*" >&2; }

if [[ ! -f "$PIN_FILE" ]]; then
  log "missing .swift-version"
  exit 1
fi
PIN="$(tr -d '[:space:]' <"$PIN_FILE")"
if [[ -z "$PIN" ]]; then
  log "empty .swift-version"
  exit 1
fi

if [[ "$(uname -s)" != "Linux" ]]; then
  log "Linux only (this host is $(uname -s))"
  exit 1
fi

if [[ ! -r /etc/os-release ]]; then
  log "missing /etc/os-release"
  exit 1
fi
# shellcheck disable=SC1091
. /etc/os-release

ARCH="$(uname -m)"
OS_ARCH_SUFFIX=""
case "$ARCH" in
  x86_64) OS_ARCH_SUFFIX="" ;;
  aarch64) OS_ARCH_SUFFIX="-aarch64" ;;
  *)
    log "unsupported arch $ARCH (need x86_64 or aarch64)"
    exit 1
    ;;
esac

case "${ID:-}:${VERSION_ID:-}" in
  ubuntu:24.04) SWIFT_PLATFORM="ubuntu24.04" ;;
  ubuntu:22.04) SWIFT_PLATFORM="ubuntu22.04" ;;
  *)
    log "unsupported ${ID:-unknown} ${VERSION_ID:-unknown}; refuse apt swift"
    exit 1
    ;;
esac

PLATFORM_DIR="$(printf '%s' "$SWIFT_PLATFORM" | tr -d '.')${OS_ARCH_SUFFIX}"
# download.swift.org names the 6.4 RELEASE tarball 6.4.0; --version is still 6.4.
ARTIFACT_IDS="$PIN"
case "$PIN" in
  *.*.*) ;;
  *.*) ARTIFACT_IDS="$PIN ${PIN}.0" ;;
esac

CACHE_DIR="$HOME/.cache/swift"
DEST=""
BIN=""
URL=""
TARBALL=""
TAR_PATH=""
SIG_PATH=""

already_ok() {
  [[ -n "$BIN" && -x "$BIN/swift" ]] || return 1
  local ver
  ver="$("$BIN/swift" --version 2>/dev/null | head -n 1 || true)"
  local pin_re
  pin_re="$(printf '%s' "$PIN" | sed 's/\./\\./g')"
  printf '%s\n' "$ver" | grep -Eq "(^|[^0-9])${pin_re}([^0-9]|$)"
}

bind_artifact() {
  local id="$1"
  TARBALL="swift-${id}-RELEASE-${SWIFT_PLATFORM}${OS_ARCH_SUFFIX}.tar.gz"
  URL="https://download.swift.org/swift-${id}-release/${PLATFORM_DIR}/swift-${id}-RELEASE/${TARBALL}"
  DEST="$HOME/.local/share/swift/swift-${id}-RELEASE-${SWIFT_PLATFORM}${OS_ARCH_SUFFIX}"
  BIN="$DEST/usr/bin"
  TAR_PATH="$CACHE_DIR/$TARBALL"
  SIG_PATH="$TAR_PATH.sig"
}

# Download $1 to $2, resuming after a dropped connection. The tarball is
# about 1 GB, and proxies (cloud sessions, some CI egress) can cut a long
# transfer partway; plain `curl --retry` would start over from byte 0.
# A 404 or other HTTP error fails at once: it is not a dropped connection.
# The GPG check below still covers the reassembled file.
fetch_resumable() {
  local url="$1" out="$2" attempt status code size length
  for attempt in 1 2 3 4 5 6 7 8; do
    status=0
    code="$(curl -fL --retry 3 --retry-delay 4 -C - -w '%{http_code}' -o "$out" "$url")" || status=$?
    if [[ "$code" == "416" && ( "$status" -eq 0 || "$status" -eq 22 ) ]]; then
      # Range not satisfiable: a resume from the end of a .partial that
      # already holds the whole file (a run cut off after the last byte,
      # before the rename). curl 8 exits 0 on it and older curl 22 under
      # -f, and neither checks the file: one longer than the server's is
      # "complete" too. Done only if its size is the server's length;
      # otherwise start over.
      size="$(wc -c < "$out" | tr -d '[:space:]')"
      length="$(curl -fsSLI "$url" 2>/dev/null | tr -d '\r' \
        | awk 'tolower($1) == "content-length:" { n = $2 } END { print n }')" || length=""
      if [[ -n "$length" && "$size" == "$length" ]]; then
        log "download already complete ($size bytes)"
        return 0
      fi
      log "cannot resume (HTTP 416, $size of ${length:-unknown} bytes); starting over"
      rm -f "$out"
      continue
    fi
    case "$status" in
      0) return 0 ;;
      33) rm -f "$out" ;;                   # server refused the range: restart
      # Connection refused, dropped or stalled, or a broken HTTP/2 or TLS
      # stream: resume from what arrived.
      7|16|18|28|35|52|55|56|92) log "download interrupted (curl $status), resuming (attempt $attempt)" ;;
      # Anything else (22 HTTP error such as the 404 for a bare pin, 77 an
      # unreadable CA file, 6 DNS) will not get better by retrying.
      *) return 1 ;;
    esac
    sleep 2
  done
  return 1
}

for id in $ARTIFACT_IDS; do
  bind_artifact "$id"
  if already_ok; then
    break
  fi
  DEST=""
  BIN=""
done

if [[ -z "$BIN" ]]; then
  bind_artifact "$PIN"
fi

log "url=$URL"
log "dest=$DEST"

if already_ok; then
  log "already installed"
  "$BIN/swift" --version >&2 || true
else
  downloaded=0
  for id in $ARTIFACT_IDS; do
    bind_artifact "$id"
    mkdir -p "$CACHE_DIR" "$(dirname "$DEST")"
    if [[ ! -s "$TAR_PATH" ]]; then
      log "trying $URL"
      if ! fetch_resumable "$URL" "$TAR_PATH.partial"; then
        rm -f "$TAR_PATH.partial"
        continue
      fi
      mv "$TAR_PATH.partial" "$TAR_PATH"
    else
      log "using cached tarball $TAR_PATH"
    fi
    log "signature=${URL}.sig"
    if ! curl -fL --retry 5 --retry-delay 4 -o "$SIG_PATH" "${URL}.sig"; then
      rm -f "$TAR_PATH" "$SIG_PATH"
      continue
    fi
    downloaded=1
    break
  done
  if [[ "$downloaded" -ne 1 ]]; then
    log "no official tarball for pin $PIN (tried: $ARTIFACT_IDS)"
    exit 1
  fi

  GNUPGHOME="$(mktemp -d "${TMPDIR:-/tmp}/swift-gpg.XXXXXX")"
  export GNUPGHOME
  cleanup_gpg() { rm -rf "$GNUPGHOME"; }
  trap cleanup_gpg EXIT
  # swift.org serves the keyring gzip-compressed; without --compressed
  # curl stores 1f 8b … and gpg reports "no valid OpenPGP data found".
  curl -fsSL --compressed "https://www.swift.org/keys/all-keys.asc" \
    | gpg --batch --import
  if ! gpg --batch --verify "$SIG_PATH" "$TAR_PATH"; then
    log "signature check failed; removed $TAR_PATH, so the next run downloads it again"
    rm -f "$TAR_PATH" "$SIG_PATH"
    exit 1
  fi
  trap - EXIT
  cleanup_gpg

  rm -rf "$DEST"
  mkdir -p "$DEST"
  tar -xzf "$TAR_PATH" -C "$DEST" --strip-components=1
  if ! already_ok; then
    log "extract did not produce Swift $PIN at $BIN/swift"
    exit 1
  fi
  "$BIN/swift" --version >&2 || true
fi

if [[ ! -x "$BIN/swift" ]]; then
  log "missing $BIN/swift"
  exit 1
fi

if [[ -n "${GITHUB_PATH:-}" ]]; then
  printf '%s\n' "$BIN" >>"$GITHUB_PATH"
fi

if [[ "$PRINT_BIN" -eq 1 ]]; then
  printf '%s\n' "$BIN"
else
  printf 'url=%s\n' "$URL"
  printf 'dest=%s\n' "$DEST"
  printf 'bin=%s\n' "$BIN"
  "$BIN/swift" --version
fi
