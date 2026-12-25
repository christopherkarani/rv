#!/bin/bash
# Builds rv: rust/release/build.sh [macos-arm64] [linux-arm64] [linux-x86_64]
#
# With RV_POSTHOG_API_KEY in the environment, the build can send its anonymous
# counts. Without it, it sends nothing.
#
# Without a name, all that this computer can build. The Linux builds are
# static and come from anywhere, the Mac's only from a Mac. Each lands in
# rust/release/out/<name> the way ~/.rv2 holds it: bin/rv, and lib/rv-linux,
# the rv that guards the inside of a box.
set -euo pipefail
cd "$(dirname "$0")/.."
out=$PWD/release/out
tools=$out/tools

names=("$@")
if [ ${#names[@]} = 0 ]; then
  names=(linux-arm64 linux-x86_64)
  [ "$(uname -s)" != Darwin ] || names=(macos-arm64)
fi

target_of() {
  case "$1" in
    macos-arm64) echo aarch64-apple-darwin ;;
    linux-arm64) echo aarch64-unknown-linux-musl ;;
    linux-x86_64) echo x86_64-unknown-linux-musl ;;
    *) echo "build: there is no build called $1" >&2; exit 2 ;;
  esac
}

# No path of the computer that builds it goes into a release.
cargo_home=${CARGO_HOME:-$HOME/.cargo}
export RUSTFLAGS="--remap-path-prefix=$PWD=rv --remap-path-prefix=$cargo_home=cargo"
export CFLAGS="-ffile-prefix-map=$cargo_home=cargo -ffile-prefix-map=$PWD=rv"
export MACOSX_DEPLOYMENT_TARGET=14.0

binary_of() { echo "$PWD/target/$(target_of "$1")/release/rv"; }

build() {
  local target
  target=$(target_of "$1")
  if [ "$1" = macos-arm64 ]; then
    cargo build --release --locked -p rv-cli --target "$target"
    return
  fi
  if [ ! -x "$tools/bin/cargo-zigbuild" ]; then
    python3 -m venv "$tools"
    "$tools/bin/pip" install --quiet --require-hashes --only-binary :all: -r release/build-tools.txt
  fi
  PATH="$tools/bin:$PATH" CARGO_ZIGBUILD_ZIG_PATH="$tools/bin/python-zig" \
    cargo zigbuild --release --locked -p rv-cli --target "$target"
}

for name in "${names[@]}"; do
  # A box runs the same kind of processor as the computer around it.
  guard=linux-${name#*-}
  build "$guard"
  [ "$name" = "$guard" ] || build "$name"
  folder=$out/$name
  rm -rf "$folder"
  mkdir -p "$folder/bin" "$folder/lib"
  cp "$(binary_of "$name")" "$folder/bin/rv"
  if [ "$name" = "$guard" ]; then
    ln "$folder/bin/rv" "$folder/lib/rv-linux" # Once on the disk and in the package.
  else
    cp "$(binary_of "$guard")" "$folder/lib/rv-linux"
  fi
  # The licences of what rv took over from others travel with it.
  cp ../LICENSE "$folder/LICENSE"
  cat ../NOTICE crates/rv-known/NOTICE > "$folder/NOTICE"
  echo "built $folder"
done
