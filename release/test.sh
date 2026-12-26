#!/bin/bash
# Tests pack.sh and install.sh with a key of its own and an rv that is a
# script. Needs no network, and touches only a folder that it deletes.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/release" "$work/home"
cp "$here"/*.sh "$work/release"
cp "$here/../Cargo.toml" "$work"
cd "$work/release"
git -C "$work" init -q
git -C "$work" remote add origin git@github.com:somebody/rv.git
version=$(sed -n 's/^version = "\(.*\)"/\1/p' "$work/Cargo.toml" | head -1)
for name in linux-arm64 linux-x86_64 macos-arm64; do
  mkdir -p "out/$name/bin" "out/$name/lib"
  printf '#!/bin/sh\n# %s\n[ "$1" = --version ] && echo "rv2 %s" || echo "asked: $*"\n' "$name" "$version" > "out/$name/bin/rv"
  echo guard > "out/$name/lib/rv-linux"
  touch "out/$name/NOTICE"
  chmod +x "out/$name/bin/rv"
done
[ "$(uname -s)" != Darwin ] || rm -r out/macos-arm64 # It would have to be signed.

ssh-keygen -q -t ed25519 -N '' -f "$work/key"
sed -i.old "s|^release_ssh_allowed_signers=.*|release_ssh_allowed_signers=\"rv-release $(cut -d ' ' -f 1,2 "$work/key.pub")\"|" install.sh
release() {
  ./pack.sh > /dev/null
  RV_RELEASE_SSH_SIGNING_KEY=$(cat "$work/key") \
    ./sign-sums.sh out/assets 2> /dev/null
}
install() { env -i HOME="$work/home" PATH=/usr/bin:/bin sh out/assets/install.sh "$@" 2>&1; }
is() { case "$2" in *"$1"*) ;; *) printf 'expected: %s\n%s\n' "$1" "$2" >&2; exit 1 ;; esac; }

release
is 'from=https://github.com/somebody/rv/releases/download/v' "$(cat out/assets/install.sh)"

# Refused, and then nothing is there.
refused() {
  is "$1" "$(install "$PWD/out/assets" && echo "it was installed")"
  [ ! -e "$work/home/.rv2" ] || { echo "a refused install left something" >&2; exit 1; }
  release
}
say_version() {
  for rv in out/linux-*/bin/rv out/macos-*/bin/rv; do
    [ ! -f "$rv" ] || { sed "s/rv2 $1/rv2 $2/" "$rv" > "$rv.new" && cat "$rv.new" > "$rv" && rm "$rv.new"; }
  done
}
say_version "$version" 9.9.9 && release && say_version 9.9.9 "$version"
refused "holds another version"
for package in out/assets/*.tar.gz; do echo x >> "$package"; done
refused "is not the file that rv's release key signed"
echo >> out/assets/SHA256SUMS
refused "SHA256SUMS was not signed by rv's release key"
rm out/assets/SHA256SUMS.sig
refused "SHA256SUMS.sig did not come from"

for _ in first again; do
  said=$(install "$PWD/out/assets")
  is "◆ rv install  $version · " "$said"
  is "✓ rv              $version · signed by rv's release key" "$said"
  is 'asked: setup --installed' "$said"
  is "rv2 $version" "$("$work/home/.local/bin/rv2" --version)"
  [ "$(ls -A "$work/home/.rv2")" = $'bin\nlib' ]
done
rm "$work/home/.local/bin/rv2" && echo mine > "$work/home/.local/bin/rv2"
is 'another program called rv2 is in' "$(install "$PWD/out/assets")"
is mine "$(cat "$work/home/.local/bin/rv2")"

# Another version that is there stays beside the new one, both of its files.
printf '#!/bin/sh\necho rv2 0.0.9\n' > "$work/home/.rv2/bin/rv"
echo older > "$work/home/.rv2/lib/rv-linux"
is "$version, in place of 0.0.9 ·" "$(install "$PWD/out/assets")"
is "rv2 0.0.9" "$("$work/home/.rv2/before/0.0.9/bin/rv")"
is older "$(cat "$work/home/.rv2/before/0.0.9/lib/rv-linux")"
is "rv2 $version" "$("$work/home/.rv2/bin/rv" --version)"

# The signing plan needs no key, no Mac and no secret.
mkdir -p out/macos-arm64/bin && touch out/macos-arm64/bin/rv
is 'codesign --force --options runtime --timestamp' "$(./sign-macos.sh --dry-run)"
echo "release scripts: all checks passed"

# A build that was made here takes the place of the one before it.
put_in() { env -i HOME="$work/home" PATH=/usr/bin:/bin sh "$1/put-in.sh" 2>&1; }
build=$(ls -d "$PWD"/out/*/bin | head -1) && build=${build%/bin}
is 'There is no build in' "$(put_in "$PWD" || :)"
cp put-in.sh "$build"
printf '#!/bin/sh\n[ "$1" = --version ] && echo "rv 10" || echo "asked: $*"\n' > "$build/bin/rv"
echo newer > "$build/lib/rv-linux"
said=$(put_in "$build")
is '✓ rv           rv 10' "$said"
is 'asked: setup' "$said"
is "rv2 $version" "$("$work/home/.rv2/bin/rv.before" --version)"
is guard "$(cat "$work/home/.rv2/lib/rv-linux.before")"
is newer "$(cat "$work/home/.rv2/lib/rv-linux")"

# Not while a box is open that shares rv's file with it.
printf '#!/bin/sh\nsleep 30\n' > "$work/home/.rv2/lib/msb" && chmod +x "$work/home/.rv2/lib/msb"
"$work/home/.rv2/lib/msb" & box=$!
sleep 0.2
is 'A box is open.' "$(put_in "$build" || :)"
mkdir -p "$work/home/.rv2/box/copies/1" && touch "$work/home/.rv2/box/copies/1/rv-linux"
is 'asked: setup' "$(put_in "$build")"
kill "$box"
