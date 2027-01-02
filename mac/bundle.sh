#!/bin/bash
# Builds rv.app from this package: the program, its fonts, and an ad-hoc
# signature. Usage: mac/bundle.sh [out-folder]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="${1:-$here/out}"
cd "$here"
swift build -c release --arch arm64
bin="$(swift build -c release --arch arm64 --show-bin-path)"

app="$out/rv.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/Fonts"
cp "$bin/RvMac" "$app/Contents/MacOS/RvMac"
for b in "$bin"/*.bundle; do [ -e "$b" ] && cp -R "$b" "$app/Contents/Resources/"; done

# Fonts, all under the SIL Open Font License.
fonts="$(mktemp -d)"
curl -fsSL https://registry.npmjs.org/geist/-/geist-1.10.0.tgz | tar xz -C "$fonts"
cp "$fonts"/package/dist/fonts/geist-sans/Geist-{Regular,Medium,SemiBold,Bold}.ttf "$app/Contents/Resources/Fonts/"
cp "$fonts"/package/dist/fonts/geist-mono/GeistMono-{Regular,Medium,SemiBold}.ttf "$app/Contents/Resources/Fonts/"
curl -fsSL -o "$app/Contents/Resources/Fonts/Newsreader.ttf" \
  "https://raw.githubusercontent.com/google/fonts/main/ofl/newsreader/Newsreader%5Bopsz,wght%5D.ttf"
rm -rf "$fonts"

version="$(grep -m1 '^version' "$here/../Cargo.toml" | sed 's/.*"\(.*\)".*/\1/')"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>rv</string>
  <key>CFBundleDisplayName</key><string>rv</string>
  <key>CFBundleIdentifier</key><string>com.rykanv.rv.mac</string>
  <key>CFBundleExecutable</key><string>RvMac</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${version:-0.0.0}</string>
  <key>CFBundleVersion</key><string>${version:-0.0.0}</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
codesign --force --deep --sign - "$app"
echo "$app"
