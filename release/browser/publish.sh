#!/bin/bash
# Publishes what build.sh made for both kinds of computer, as one image, and
# then gets it the way everybody can, without a sign-in:
#   release/browser/publish.sh <image> <folder with the files>
#
# rv looks for a file by its hash, and the rv that people have looks for an old
# one, so a version that is out is never written over.
# PLAIN_HTTP=1 is for a registry of one's own, to try this script.
set -euo pipefail
image=$1
made=$(cd "$2" && pwd)
version=$(sed -n 's/^ARG VERSION=//p' "$(dirname "$0")/Containerfile")
tls=--tls-verify=$([ "${PLAIN_HTTP:-}" = 1 ] && echo false || echo true)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

out=$(skopeo list-tags "$tls" "docker://$image")
if jq -e --arg version "$version" '.Tags | index($version)' <<< "$out" > /dev/null; then
  echo "publish: $version is out already; give the Containerfile a new VERSION" >&2
  exit 1
fi

list=$image:$version
buildah manifest create "$list" > /dev/null
for arch in amd64 arm64; do
  buildah manifest add "$list" "oci-archive:$made/browser-$arch.oci.tar" > /dev/null
done
buildah manifest push --all "$tls" "$list" "docker://$list"

for arch in amd64 arm64; do
  skopeo copy --quiet --src-no-creds "--src-${tls#--}" --override-os linux --override-arch "$arch" "docker://$list" "dir:$work/$arch"
  file=$made/browser-$arch.tar.gz
  cmp "$file" "$work/$arch/$(sha256sum "$file" | cut -d ' ' -f 1)" ||
    { echo "publish: what is out for $arch is not what was made" >&2; exit 1; }
done
echo "$list is out, for amd64 and arm64"
