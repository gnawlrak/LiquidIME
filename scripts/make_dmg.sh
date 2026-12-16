#!/bin/zsh
# make_dmg.sh — 打包公开版 .dmg: build/release/LiquidIME-<版本>.dmg
# 可选环境变量:
#   APPLE_NOTARY_PROFILE="notarytool-profile"
set -euo pipefail
cd "$(dirname "$0")/.."

APP_PATH="${1:-build/release/LiquidIME.app}"
[[ -d "$APP_PATH" ]] || { echo "未找到 $APP_PATH，请先运行 scripts/release_export.sh" >&2; exit 1; }

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")"
OUT_DIR="build/release"
OUT="$OUT_DIR/LiquidIME-$VERSION.dmg"
STAGE="$OUT_DIR/dmgstage"

/usr/bin/trash "$STAGE" "$OUT" 2>/dev/null || true
mkdir -p "$STAGE"
ditto "$APP_PATH" "$STAGE/LiquidIME.app"
ln -s "/Library/Input Methods" "$STAGE/Input Methods"

hdiutil create -volname "LiquidIME $VERSION" \
    -srcfolder "$STAGE" \
    -ov -format UDZO \
    "$OUT"

if [[ -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$OUT" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
    xcrun stapler staple "$OUT"
fi

/usr/bin/trash "$STAGE" 2>/dev/null || true
echo "✓ DMG 打包完成: $OUT"
