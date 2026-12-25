#!/usr/bin/env bash
# Scripts/build-erofs-utils.sh — build the pinned mkfs.erofs and fsck.erofs
# that make the agent image's root file (Linux only).
#
#   Scripts/build-erofs-utils.sh <out-dir>
#
# Ubuntu 24.04's own 1.7.1 must not be used: from a tar archive it writes
# some small files so that neither fsck.erofs nor the kernel can read them
# back (seen on the agent image's zoneinfo/Etc/UTC, whatever the options).
#
# Needs autoconf, automake, libtool, pkg-config, make, a C compiler, and
# the liblz4 and libuuid headers.
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'usage: Scripts/build-erofs-utils.sh <out-dir>\n' >&2
  exit 2
fi
VERSION=1.9.1
SHA256=a9ef5ab67c4b8d2d3e9ed71f39cd008bda653142a720d8a395a36f1110d0c432
URL="https://codeload.github.com/erofs/erofs-utils/tar.gz/refs/tags/v$VERSION"

mkdir -p "$1"
OUT="$(cd "$1" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rv-erofs-utils.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 --proto '=https' -o "$WORK/source.tar.gz" "$URL"
if [[ "$(sha256sum "$WORK/source.tar.gz" | cut -d' ' -f1)" != "$SHA256" ]]; then
  printf 'build-erofs-utils: SHA-256 mismatch for %s\n' "$URL" >&2
  exit 1
fi
mkdir "$WORK/source"
tar -xzf "$WORK/source.tar.gz" -C "$WORK/source" --strip-components=1
if ! (
  cd "$WORK/source"
  ./autogen.sh
  ./configure --enable-multithreading --disable-fuse --disable-lzma --without-libzstd --without-zlib --without-selinux
  make -j"$(nproc)"
) > "$WORK/build.log" 2>&1; then
  tail -n 30 "$WORK/build.log" >&2
  printf 'build-erofs-utils: the build failed\n' >&2
  exit 1
fi
install -m 755 "$WORK/source/mkfs/mkfs.erofs" "$WORK/source/fsck/fsck.erofs" "$OUT/"
