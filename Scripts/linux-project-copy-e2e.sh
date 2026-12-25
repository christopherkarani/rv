#!/usr/bin/env bash
# Scripts/linux-project-copy-e2e.sh [COMMAND [ARG...]]
#
# Runs the tests of rv's private copy of a project (Linux) on the file
# systems projects live on, each a disk image mounted for this run: ext4,
# ext4 that folds case, btrfs, XFS and tmpfs, with the project and the copy
# on the same one and on different ones, and a disk too small for a copy.
#
# COMMAND runs the test bundle and takes `--filter PATTERN`; by default the
# bundle `swift build --target RVIsolationTests-test-runner` left. Mounting
# needs root, so this uses sudo when it is not root. The tests themselves
# run as you: root reads what a project's owner may not. As root, set
# RV_COPY_TEST_USER to the number of another user to run them as. A kernel
# without case folding (no CONFIG_UNICODE) needs RV_COPY_TEST_NO_FOLDING=1.
set -euo pipefail

cd "$(dirname "$0")/.."
if [[ $# -gt 0 ]]; then
  bundle=("$@")
else
  bundle=(swift test --skip-build --test-product RVIsolationTests)
fi

as_root=()
owner="$(id -u)"
as_owner=()
if [[ "$owner" -ne 0 ]]; then
  as_root=(sudo)
else
  owner="${RV_COPY_TEST_USER:?as root, say which user runs the tests}"
  as_owner=(setpriv --reuid "$owner" --regid "$owner" --clear-groups)
fi

work="$(mktemp -d /tmp/rv-project-copy.XXXXXX)"
mounted=()
clean_up() {
  local folder
  for folder in "${mounted[@]}"; do
    "${as_root[@]}" umount "$folder" || true
  done
  # Only the images and the empty folders this run made are left in it.
  rm -f "$work"/*.img
  "${as_root[@]}" rmdir "$work"/*/ 2>/dev/null || true
  rmdir "$work"
}
trap clean_up EXIT
chmod 0755 "$work"

# name, size, then what makes the file system in an image
disk() {
  local name="$1" size="$2"
  shift 2
  mkdir "$work/$name"
  if [[ "$name" == tmpfs ]]; then
    "${as_root[@]}" mount -t tmpfs -o "size=$size" tmpfs "$work/$name"
  else
    # Takes room on the disk only as it is written.
    truncate -s "$size" "$work/$name.img"
    "$@" "$work/$name.img" >/dev/null
    "${as_root[@]}" mount -o loop "$work/$name.img" "$work/$name"
  fi
  mounted+=("$work/$name")
  "${as_root[@]}" chown "$owner" "$work/$name"
}

# where projects go, where copies go, least tests, then more environment
check() {
  local projects="$1" copies="$2" least="$3"
  shift 3
  printf '\n== projects on %s, copies on %s\n' "$projects" "$copies"
  "${as_owner[@]}" env "RV_COPY_TEST_PROJECTS=$work/$projects" "RV_COPY_TEST_COPIES=$work/$copies" "$@" \
    Scripts/require-tests-ran.sh "$least" "${bundle[@]}" --filter "$filter"
}

disk ext4 2G mkfs.ext4 -q
[[ -n "${RV_COPY_TEST_NO_FOLDING:-}" ]] || disk folding 2G mkfs.ext4 -q -O casefold
disk btrfs 2G mkfs.btrfs -q
disk xfs 2G mkfs.xfs -q -m reflink=1
disk tmpfs 1G
disk small 64M mkfs.ext4 -q

filter='ProjectCopyTests|ProjectCopyPublishTests|ProjectCopyRecoveryTests'
check ext4 ext4 50
check btrfs btrfs 50
check xfs xfs 50
check tmpfs tmpfs 50
check btrfs ext4 50
check ext4 xfs 50
check tmpfs btrfs 50
if [[ -n "${RV_COPY_TEST_NO_FOLDING:-}" ]]; then
  printf '\nnot checked: a folder that folds case\n'
else
  check folding ext4 50
fi
filter=aDiskWithoutTheRoomRefusesInPlainWords
check ext4 small 1 RV_COPY_TEST_SMALL_DISK=1
printf '\nlinux-project-copy-e2e: ok\n'
