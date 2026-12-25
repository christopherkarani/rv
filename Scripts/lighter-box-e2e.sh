#!/usr/bin/env bash
# Use rv's lighter box, for Linux machines that can't run rv's VM.
#
#   Scripts/lighter-box-e2e.sh [--offline]
#
# Tests the cage alone first (Sources/rv-c/tests/agent_cage_test.sh), against
# this machine's kernel. Then builds rv, its workspace host and their helpers,
# in debug with the Linux box switched on, and runs lighter-box-proof.py:
# `rv box` and `rv claude` as a person uses them, what a program in the box
# can't reach, and how a box ends.
#
# --offline leaves out the check that needs the internet, and says so.
#
# Needs a Linux host with Landlock ABI 4 (6.7 or newer), Swift, clang, git,
# curl and python3, where /dev/kvm is missing or not usable by this account.
# The proof works in the home of the account that runs it, which can't be
# root's and can't have an rv: run it as another one.
#
# Exit 0 = every check passed, 1 = one failed, 2 = usage or this host cannot
# run it.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROOF=("$ROOT/Scripts/lighter-box-proof.py")

die() { printf 'lighter-box-e2e: %s\n' "$1" >&2; exit "${2:-1}"; }
usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --offline) PROOF+=(--offline); shift ;;
    *) usage ;;
  esac
done
[[ "$(uname -s)" == Linux ]] || die "needs a Linux host" 2
[[ "$(id -u)" != 0 ]] || die "root gets no lighter box: run this from another account" 2
[[ ! -r /dev/kvm || ! -w /dev/kvm ]] || die "this account can use /dev/kvm, so rv would start its VM" 2
account="$(getent passwd "$(id -u)" | cut -d: -f6)"
[[ ! -e "$account/.config/rv" ]] || die "$account/.config/rv exists: run this from an account that has no rv" 2
for tool in swift clang git curl python3; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool" 2
done

RUN="$(mktemp -d "${TMPDIR:-/tmp}/rv-lighter.XXXXXX")"
trap 'rm -rf "$RUN"' EXIT
mkdir "$RUN/bin"

CC=clang "$ROOT/Sources/rv-c/tests/agent_cage_test.sh" "$RUN/cage"

# A release build has no such switch (docs/security/linux-firecracker.md).
export RV_LINUX_BOX=1
cd "$ROOT"
for product in rv rv-workspace-host rv-isolation-exec rv-microvm; do
  swift build --product "$product" >&2 || die "cannot build $product"
  cp "$(swift build --show-bin-path)/$product" "$RUN/bin/"
done
python3 "${PROOF[@]}" --bin "$RUN/bin"
