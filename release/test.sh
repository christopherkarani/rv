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
  printf '#!/bin/sh\n# %s\n[ "$1" = --version ] && echo "rv %s" || echo "asked: $*"\n' "$name" "$version" > "out/$name/bin/rv"
  echo guard > "out/$name/lib/rv-linux"
  touch "out/$name/LICENSE" "out/$name/NOTICE"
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
  [ ! -e "$work/home/.rv" ] || { echo "a refused install left something" >&2; exit 1; }
  release
}
say_version() {
  for rv in out/linux-*/bin/rv out/macos-*/bin/rv; do
    [ ! -f "$rv" ] || { sed "s/rv $1/rv $2/" "$rv" > "$rv.new" && cat "$rv.new" > "$rv" && rm "$rv.new"; }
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
  is "rv $version" "$("$work/home/.local/bin/rv" --version)"
  [ "$(ls -A "$work/home/.rv")" = $'bin\nlib' ]
done
rm "$work/home/.local/bin/rv" && echo mine > "$work/home/.local/bin/rv"
is 'another program called rv is in' "$(install "$PWD/out/assets")"
is mine "$(cat "$work/home/.local/bin/rv")"

# Another version that is there stays beside the new one, both of its files.
printf '#!/bin/sh\necho rv 0.0.9\n' > "$work/home/.rv/bin/rv"
echo older > "$work/home/.rv/lib/rv-linux"
is "$version, in place of 0.0.9 ·" "$(install "$PWD/out/assets")"
is "rv 0.0.9" "$("$work/home/.rv/before/0.0.9/bin/rv")"
is older "$(cat "$work/home/.rv/before/0.0.9/lib/rv-linux")"
is "rv $version" "$("$work/home/.rv/bin/rv" --version)"

# Its counts, to a stand-in for PostHog.
cat > "$work/posthog.py" <<'EOF'
import http.server, sys
class Door(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        said = self.rfile.read(int(self.headers["Content-Length"]))
        with open(sys.argv[1], "ab") as to: to.write(said + b"\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *_): pass
door = http.server.HTTPServer(("127.0.0.1", 0), Door)
print(door.server_port, flush=True)
door.serve_forever()
EOF
heard=$work/heard && : > "$heard"
python3 "$work/posthog.py" "$heard" > "$work/port" & posthog=$!
trap 'kill "$posthog" 2> /dev/null || :; rm -rf "$work"' EXIT
until [ -s "$work/port" ]; do sleep 0.1; done
counted() { env -i HOME="$work/counted" PATH=/usr/bin:/bin NO_PROXY=127.0.0.1 "RV_POSTHOG_HOST=http://127.0.0.1:$(cat "$work/port")" "$@" sh out/assets/install.sh "$PWD/out/assets" 2>&1; }
hears() { # how many events there are, once nothing more is on its way
  for _ in $(seq 50); do [ "$(wc -l < "$heard")" -lt "$1" ] || break; sleep 0.1; done
  [ "$(wc -l < "$heard")" -eq "$1" ] || { echo "expected $1 events:" >&2; cat "$heard" >&2; exit 1; }
}
mkdir "$work/counted" && RV_POSTHOG_API_KEY=phc_test release
is 'opt out: DO_NOT_TRACK=1' "$(counted)" && hears 1
is '"event":"install_started"' "$(cat "$heard")"
python3 - "$heard" <<'EOF'
import json, re, sys
[line] = open(sys.argv[1])
said = json.loads(line)
[event] = said["batch"]
about = event["properties"]
assert said["api_key"] == "phc_test" and about["product"] == "rv", said
assert re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", about["distinct_id"]), said
assert about["os"] in ("linux", "macos") and about["arch"] in ("aarch64", "x86_64"), said
EOF
for no in DO_NOT_TRACK=1 RV_ANALYTICS=0 RV_ANALYTICS=Off CI=true; do
  case "$(counted "$no")" in *nalytics*) echo "$no is not heard" >&2; exit 1 ;; esac
done
echo '{"analytics": {"enabled": false}}' > "$work/counted/.rv/config.json"
is 'asked: setup' "$(counted)" && sleep 0.5 && hears 1
rm "$work/counted/.rv/config.json" && rm out/assets/SHA256SUMS.sig
is 'did not come from' "$(counted || :)" && hears 3
is '"step":"download","exit_code":1,"result":"failed"' "$(cat "$heard")"
# One that nobody answers changes nothing.
kill "$posthog" && RV_POSTHOG_API_KEY=phc_test release
is 'asked: setup' "$(counted)"
! RV_POSTHOG_API_KEY='phc_|x' ./pack.sh > /dev/null 2>&1
release

# The signing plan needs no key, no Mac and no secret.
mkdir -p out/macos-arm64/bin && touch out/macos-arm64/bin/rv
is 'codesign --force --options runtime --timestamp' "$(./sign-macos.sh --dry-run)"
echo "release scripts: all checks passed"

# The rv from before, with its daemon, goes first. Nothing changes until then.
mkdir -p "$work/older/.local/bin" && touch "$work/older/.local/bin/rvd"
is 'take it off first with  rv uninstall' "$(env -i HOME="$work/older" PATH=/usr/bin:/bin sh "$PWD/out/assets/install.sh" "$PWD/out/assets" 2>&1 || :)"
[ ! -e "$work/older/.rv" ]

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
is "rv $version" "$("$work/home/.rv/bin/rv.before" --version)"
is guard "$(cat "$work/home/.rv/lib/rv-linux.before")"
is newer "$(cat "$work/home/.rv/lib/rv-linux")"

# What rv2 left comes along, once, and nothing goes through a link of a box.
two=$work/two && old=$two/.rv2
mkdir -p "$old/bin" "$old/lib" "$old/keys" "$two/.local/bin" "$two/.grok/hooks" "$old/box/home/claude/.rv2/bin" \
  "$old/box/home/codex/.rv2" "$old/box/copies/1" "$work/away"
cp "$build/bin/rv" "$old/bin/rv" && cp "$build/lib/rv-linux" "$old/lib/rv-linux"
echo mine > "$old/keys/index.json" && ln -s "$old/bin/rv" "$two/.local/bin/rv2" && ln -s "$work/away" "$old/box/home/codex/.rv"
echo "'$old/bin/rv' hook grok" > "$two/.grok/hooks/rv2.json"
two() { env -i HOME="$two" PATH=/usr/bin:/bin sh "$build/put-in.sh" 2>&1; }
is 'has not come home yet' "$(two || :)" && [ -d "$old" ] && [ ! -L "$old" ]
rmdir "$old/box/copies/1"
mkdir -p "$old/box/cache/vmdk" && echo "RW 240 FLAT \"$old/box/cache/a.erofs\" 0" > "$old/box/cache/vmdk/a.vmdk"
touch "$two/.local/bin/rvd" && is 'An older rv is on this computer' "$(two || :)" && rm "$two/.local/bin/rvd"
said=$(two)
is 'Moved' "$said" && is 'asked: setup' "$said"
is mine "$(cat "$two/.rv/keys/index.json")"
is "\"$two/.rv/box/cache/a.erofs\"" "$(cat "$two/.rv/box/cache/vmdk/a.vmdk")"
[ -d "$two/.rv/box/home/claude/.rv/bin" ] && [ -L "$old" ] && [ -x "$old/bin/rv" ]
[ -L "$two/.rv/box/home/codex/.rv" ] && [ -z "$(ls -A "$work/away")" ]
[ ! -e "$two/.grok/hooks/rv2.json" ] && [ ! -L "$two/.local/bin/rv2" ] && [ -L "$two/.local/bin/rv" ]
said=$(two) && [ ! -e "$old" ] && [ ! -L "$old" ] && is mine "$(cat "$two/.rv/keys/index.json")"

# Not while a box is open that shares rv's file with it.
printf '#!/bin/sh\nsleep 30\n' > "$work/home/.rv/lib/msb" && chmod +x "$work/home/.rv/lib/msb"
"$work/home/.rv/lib/msb" & box=$!
sleep 0.2
is 'A box is open.' "$(put_in "$build" || :)"
mkdir -p "$work/home/.rv/box/copies/1" && touch "$work/home/.rv/box/copies/1/rv-linux"
is 'asked: setup' "$(put_in "$build")"
kill "$box"
