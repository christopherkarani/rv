#!/usr/bin/env bash
# Makes the files an rv box on Linux boots, from the images agent-image.json
# pins by digest: the root filesystem as one read-only EROFS file, and the
# guest kernel. A Mac unpacks the image itself; Linux downloads these.
#
# usage:
#   build-linux.sh [--arch ARCH] [--addon NAME] [--fast | --published] [--cache DIR] [--tools DIR] OUT
#
#   --arch ARCH    x86_64 or aarch64 (default: this machine's). Either works
#                  on either: the image is only copied, never run.
#   --fast         lz4 at its default level: 17% bigger, five times quicker.
#                  For tests; a release uses the default, lz4hc.
#   --published    make no root filesystem: download the one agent-image.json
#                  pins, as rv does. Needs no docker and no tools.
#   --cache DIR    keep the kernel here for the next run
#   --tools DIR    where Scripts/build-erofs-utils.sh put its tools; without
#                  it they are built first
#   --addon NAME   an add-on of agent-image.json instead of the agent image
#
# Leaves in OUT, for version V and architecture A:
#   rv-agent-V-A.erofs and rv-guest-kernel-K-A, or rv-agent-NAME-V-A.erofs
#   A.json          url, sha256 and bytes of each, as agent-image.json's
#                   "linux" holds them. The url is where the agent-image
#                   workflow publishes them.
#
# Needs docker, curl, zstd, python3, and what Scripts/build-erofs-utils.sh
# names. The kernel's SHA-256 is pinned in linux-assets.tsv.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
manifest="$here/agent-image.json"
downloads="https://github.com/christopherkarani/rv/releases/download"
# GitHub refuses a release asset of 2 GiB.
largest=$((1900 * 1024 * 1024))

say() { printf 'build-linux: %s\n' "$*" >&2; }
die() { say "$1"; exit "${2:-1}"; }
usage() { sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 64; }

arch=$(uname -m)
compression=lz4hc,9
cache=""
tools=""
addon=""
published=""
out=""
while [ $# -gt 0 ]; do
  case "$1" in
    --arch) arch="${2:?--arch needs a value}"; shift 2 ;;
    --fast) compression=lz4; shift ;;
    --published) published=1; shift ;;
    --cache) cache="${2:?--cache needs a value}"; shift 2 ;;
    --tools) tools="${2:?--tools needs a value}"; shift 2 ;;
    --addon) addon="${2:?--addon needs a name}"; shift 2 ;;
    -*) usage ;;
    *) [ -z "$out" ] || usage; out="$1"; shift ;;
  esac
done
[ -n "$out" ] || usage
case "$arch" in
  x86_64) platform=linux/amd64 ;;
  aarch64) platform=linux/arm64 ;;
  *) die "no Linux box for $arch" 64 ;;
esac
case "$addon" in *[!a-z0-9-]*) die "bad add-on name: $addon" 64 ;; esac
needs=(curl zstd python3 tar sha256sum)
[ -n "$published" ] || needs+=(docker)
for tool in "${needs[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool" 2
done

mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/rv-linux-image.XXXXXX")
container=""
cleanup() {
  [ -z "$container" ] || docker rm -f "$container" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
if [ -n "$cache" ]; then
  mkdir -p "$cache"
  cache=$(cd "$cache" && pwd)
else
  cache="$work"
fi

# field KEY: of the agent image, or of the add-on.
field() {
  python3 -I - "$manifest" "$addon" "$1" <<'PY'
import json, sys
image = json.load(open(sys.argv[1]))
if sys.argv[2]:
    image = next((a for a in image["addons"] if a["name"] == sys.argv[2]), None) or sys.exit("no such add-on")
print(image[sys.argv[3]])
PY
}
kernel_asset() { awk -F'\t' -v a="$arch" -v f="$1" '$1 == a && $2 == "kernel" { print $f }' "$here/linux-assets.tsv"; }
is_sha() { [ -f "$2" ] && [ "$(sha256sum "$2" | cut -d' ' -f1)" = "$1" ]; }

# The kernel is one file in a 1.5 GB archive, so the pin is on the file:
# reading stops once it is out, and only it is kept.
get_kernel() {
  local sha member
  sha=$(kernel_asset 3)
  member=$(kernel_asset 4)
  if ! is_sha "$sha" "$cache/$sha"; then
    say "fetching the guest kernel"
    curl -fsSL --retry 3 --proto '=https' "$(kernel_asset 5)" 2>/dev/null | zstd -dc 2>/dev/null \
      | tar -xO --occurrence=1 "./opt/kata/share/kata-containers/$member" > "$work/kernel.part" || true
    is_sha "$sha" "$work/kernel.part" || die "SHA-256 mismatch for the guest kernel"
    mv "$work/kernel.part" "$cache/$sha"
  fi
  cp "$cache/$sha" "$out/$kernel_name"
}

# The image goes straight from docker into the file: nothing is unpacked here.
make_root() {
  local reference
  reference="$(field repository)@$(field digest)"
  say "making $root_name from $reference"
  docker pull --quiet --platform "$platform" "$reference" >/dev/null
  # An add-on is FROM scratch and names no command; this one never runs.
  container=$(docker create --platform "$platform" "$reference" /none)
  docker export "$container" | "$tools/mkfs.erofs" --quiet "-z$compression" -C65536 --tar=f "$out/$root_name"
  docker rm -f "$container" >/dev/null
  container=""
  "$tools/fsck.erofs" --extract "$out/$root_name" >/dev/null || die "$root_name does not read back"
  [ "$(stat -c %s "$out/$root_name")" -le "$largest" ] || die "$root_name is too big for a GitHub release"
}

# The file a release made, checked against the pin that rv checks it against.
fetch_root() {
  local url sha
  url=$(pinned_root url)
  sha=$(pinned_root sha256)
  [ -n "$sha" ] || die "agent-image.json pins no $root_name yet"
  [ "$url" = "$downloads/$tag/$root_name" ] || die "agent-image.json pins another file than $root_name: $url"
  say "fetching $root_name"
  curl -fsSL --retry 5 --proto '=https' -o "$out/$root_name" "$url"
  is_sha "$sha" "$out/$root_name" || die "SHA-256 mismatch for $root_name"
}

# pinned_root KEY: of the root filesystem for $arch. Empty when none is pinned.
pinned_root() {
  python3 -I - "$manifest" "$addon" "$arch" "$1" <<'PY'
import json, sys
image = json.load(open(sys.argv[1]))
if sys.argv[2]:
    image = next((a for a in image["addons"] if a["name"] == sys.argv[2]), {})
files = image.get("linux", {}).get(sys.argv[3], {})
print(files.get("root", files).get(sys.argv[4], ""))
PY
}

version=$(field version)
tag="agent-image${addon:+-$addon}-$version"
root_name="rv-agent${addon:+-$addon}-$version-$arch.erofs"
kernel_name=""
if [ -z "$addon" ]; then
  kernel_name="rv-guest-kernel-$(kernel_asset 4 | sed 's/^vmlinux-//')-$arch"
fi

if [ -z "$published" ] && [ -z "$tools" ]; then
  tools="$work/erofs"
  "$repo/Scripts/build-erofs-utils.sh" "$tools"
fi
[ -z "$kernel_name" ] || get_kernel
if [ -n "$published" ]; then fetch_root; else make_root; fi

python3 -I - "$out" "$arch" "$downloads/$tag" "$root_name" "$kernel_name" <<'PY'
import hashlib, json, os, sys
out, arch, base, root, kernel = sys.argv[1:]
def described(name):
    with open(os.path.join(out, name), "rb") as file:
        digest = hashlib.file_digest(file, "sha256").hexdigest()
    return {"url": f"{base}/{name}", "sha256": digest, "bytes": os.path.getsize(os.path.join(out, name))}
files = {"root": described(root), "kernel": described(kernel)} if kernel else described(root)
with open(os.path.join(out, f"{arch}.json"), "w") as file:
    json.dump({arch: files}, file, indent=2)
    file.write("\n")
PY
cat "$out/$arch.json"
