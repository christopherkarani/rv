#!/bin/bash
# Makes the files of a release from what build.sh built:
#   release/pack.sh [address the files will be downloaded from]
#
# In release/out/assets then are one rv-<version>-<name>.tar.gz per build,
# SHA256SUMS, and an install.sh that knows the address. It publishes nothing.
# The order of a release:
#   build.sh, sign-macos.sh, pack.sh, then
#   sign-sums.sh out/assets
set -euo pipefail
cd "$(dirname "$0")"
assets=$PWD/out/assets
address=${1:-}

version=$(sed -n 's/^version = "\(.*\)"/\1/p' ../Cargo.toml | head -1)
if [ -z "$address" ]; then
  repo=$(git remote get-url origin | sed -e 's/\.git$//' -e 's|^git@github.com:|https://github.com/|')
  address=$repo/releases/download/v$version
fi

rm -rf "$assets"
mkdir -p "$assets"
for folder in out/macos-* out/linux-*; do
  [ -d "$folder" ] || continue
  if [ "$(uname -s)" = Darwin ] && [[ $folder == *macos* ]]; then
    signature=$(codesign -dvv "$folder/bin/rv" 2>&1) || true
    [[ $signature == *Authority=Developer\ ID\ Application* ]] ||
      { echo "pack: $folder/bin/rv is not signed; run sign-macos.sh first" >&2; exit 1; }
  fi
  # Else a Mac's tar adds a second file for the attributes of each.
  COPYFILE_DISABLE=1 tar -czf "$assets/rv-$version-${folder#out/}.tar.gz" -C "$folder" LICENSE NOTICE bin lib
done
sed -e "s|^from=.*|from=$address|" -e "s|^version=.*|version=$version|" install.sh > "$assets/install.sh"
cd "$assets"
if command -v sha256sum > /dev/null; then sum="sha256sum"; else sum="shasum -a 256"; fi
$sum ./*.tar.gz | sed 's|\./||' > SHA256SUMS
cat SHA256SUMS
