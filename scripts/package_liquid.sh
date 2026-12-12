#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product afm-input
mkdir -p build
output=$(mktemp -d "$PWD/build/local.XXXXXXXX")
app="$output/LiquidIME.app"
resources="$app/Contents/Resources"
mkdir -p "$app/Contents/MacOS" "$resources"
xcrun strip -S -o "$app/Contents/MacOS/LiquidInput" .build/release/afm-input
cp scripts/Info.plist "$app/Contents/Info.plist"
cp LICENSE THIRD_PARTY.md "$resources/"
cp -R LICENSES "$resources/"
if [[ -n ${LIQUID_CHAR_META:-} ]]; then
    cp "$LIQUID_CHAR_META" "$resources/char-meta.tsv"
fi
swift scripts/make_icon.swift "$output"
cp "$output/menu_icon.pdf" "$resources/"
iconset="$output/LiquidIME.iconset"
mkdir "$iconset"
cp "$output/icon_16.png" "$iconset/icon_16x16.png"
cp "$output/icon_32.png" "$iconset/icon_16x16@2x.png"
cp "$output/icon_32.png" "$iconset/icon_32x32.png"
cp "$output/icon_64.png" "$iconset/icon_32x32@2x.png"
cp "$output/icon_128.png" "$iconset/icon_128x128.png"
cp "$output/icon_256.png" "$iconset/icon_128x128@2x.png"
cp "$output/icon_256.png" "$iconset/icon_256x256.png"
iconutil -c icns "$iconset" -o "$resources/AppIcon.icns"
plutil -lint "$app/Contents/Info.plist"
codesign --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
printf 'Built %s\n' "$app"
