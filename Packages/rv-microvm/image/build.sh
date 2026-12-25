#!/usr/bin/env bash
# Builds the rv agent image (plan piece 1.1) for linux/arm64 and linux/amd64
# from agent-image.json. The micro-VM on the Mac (rv-microvm) and the Linux
# Firecracker guest boot the same image.
#
# usage:
#   build.sh                 build both platforms into the local buildx cache
#   build.sh --load ARCH     build one platform (arm64 | amd64) and load it
#                            into the local docker image store
#   build.sh --push          build both and push to the manifest's repository;
#                            prints the manifest-list digest to pin in
#                            agent-image.json ("digest") for the release
#                            (.github/workflows/agent-image.yml runs this)
#   build.sh --oci ARCH DIR  build one platform into an OCI layout directory,
#                            for `rv-microvm prepare --image <ref> --load DIR`
#                            on a Mac before the image is published
#   build.sh --print-args    print the build arguments and exit (no docker)
#   build.sh --addon NAME ...
#                            the same, for an add-on in agent-image.json's
#                            "addons" (addons/NAME/Containerfile), pushed
#                            to the add-on's own repository: `swift`, `browser`
#
# Reproducibility: the base image is pinned by digest, the four npm agents
# by exact version, apt packages come from the base's Debian release, and
# SOURCE_DATE_EPOCH is the commit time of agent-image.json so layer
# timestamps do not move between rebuilds. The Antigravity CLI has no
# version pin upstream; the version that installed is written to
# /etc/rv/agent-image inside the image.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
manifest="$here/agent-image.json"

field() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2], {"d": d}))' "$manifest" "$1"; }
agent_version() { field "next(a['version'] for a in d['agents'] if a['command']=='$1')"; }
# The npm package of an `npm:<package>` source.
agent_package() { field "next(a['source'] for a in d['agents'] if a['command']=='$1').removeprefix('npm:')"; }

platforms=$(field "','.join(d['platforms'])")
containerfile="$here/Containerfile"
context="$here"
if [ "${1:-}" = "--addon" ]; then
  addon="${2:?--addon needs a name}"
  shift 2
  case "$addon" in *[!a-z0-9-]*|"") echo "bad add-on name: $addon" >&2; exit 64 ;; esac
  addon_field() { field "next(a['$1'] for a in d['addons'] if a['name']=='$addon')"; }
  repository=$(addon_field repository) || { echo "no add-on $addon in agent-image.json" >&2; exit 64; }
  version=$(addon_field version)
  containerfile="$here/addons/$addon/Containerfile"
  context="$here/addons/$addon"
  args=(
    --build-arg "SOURCE=$(addon_field source)"
    --build-arg "ADDON_VERSION=$version"
  )
else
  base=$(field "d['base']")
  repository=$(field "d['repository']")
  version=$(field "d['version']")
  args=(
    --build-arg "BASE=$base"
    --build-arg "CLAUDE_CODE_VERSION=$(agent_version claude)"
    --build-arg "CODEX_VERSION=$(agent_version codex)"
    --build-arg "OPENCODE_PACKAGE=$(agent_package opencode)"
    --build-arg "OPENCODE_VERSION=$(agent_version opencode)"
    --build-arg "PI_VERSION=$(agent_version pi)"
    --build-arg "RV_IMAGE_VERSION=$version"
  )
fi

case "${1:-}" in
  --print-args)
    printf '%s\n' "${args[@]}"
    exit 0
    ;;
esac

epoch=$(git -C "$here" log -1 --format=%ct -- agent-image.json 2>/dev/null || true)
export SOURCE_DATE_EPOCH="${epoch:-0}"

common=(buildx build -f "$containerfile" "${args[@]}"
  --build-arg "SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH"
  --provenance=false -t "$repository:$version" "$context")

case "${1:-}" in
  "")
    docker "${common[@]}" --platform "$platforms"
    ;;
  --load)
    arch="${2:?--load needs arm64 or amd64}"
    case "$arch" in arm64|amd64) ;; *) echo "unknown arch: $arch" >&2; exit 64 ;; esac
    docker "${common[@]}" --platform "linux/$arch" --load
    ;;
  --oci)
    arch="${2:?--oci needs arm64 or amd64}"
    dest="${3:?--oci needs a destination directory}"
    case "$arch" in arm64|amd64) ;; *) echo "unknown arch: $arch" >&2; exit 64 ;; esac
    docker "${common[@]}" --platform "linux/$arch" --output "type=oci,tar=false,dest=$dest"
    ;;
  --push)
    docker "${common[@]}" --platform "$platforms" --push
    docker buildx imagetools inspect "$repository:$version" --format '{{json .Manifest.Digest}}'
    ;;
  *)
    sed -n '/^# usage:/,/^#$/p' "$0" >&2
    exit 64
    ;;
esac
