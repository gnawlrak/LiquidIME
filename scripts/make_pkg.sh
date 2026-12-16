#!/bin/zsh
# make_pkg.sh — 打包公开版 .pkg 安装器: build/release/LiquidIME-<版本>.pkg
# 可选环境变量:
#   DEVELOPER_ID_INSTALLER="Developer ID Installer: ..."
#   APPLE_NOTARY_PROFILE="notarytool-profile"
set -euo pipefail
cd "$(dirname "$0")/.."

APP_PATH="${1:-build/release/LiquidIME.app}"
[[ -d "$APP_PATH" ]] || { echo "未找到 $APP_PATH，请先运行 scripts/release_export.sh" >&2; exit 1; }

VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP_PATH/Contents/Info.plist")"
IDENT="com.gnawlrak.inputmethod.liquidime.pkg"
OUT_DIR="build/release"
COMPONENT="$OUT_DIR/LiquidIME-component.pkg"
OUT="$OUT_DIR/LiquidIME-$VERSION.pkg"
STAGE="$OUT_DIR/pkgroot/Library/Input Methods"
SCRIPTS_DIR="$OUT_DIR/pkgscripts"

/usr/bin/trash "$OUT_DIR/pkgroot" "$SCRIPTS_DIR" "$COMPONENT" "$OUT" 2>/dev/null || true
mkdir -p "$STAGE" "$SCRIPTS_DIR"
ditto "$APP_PATH" "$STAGE/LiquidIME.app"

cat > "$SCRIPTS_DIR/postinstall" <<'POST'
#!/bin/bash
set -u
APP="/Library/Input Methods/LiquidIME.app"
BIN="$APP/Contents/MacOS/LiquidInput"
[ -x "$BIN" ] || { echo "引擎二进制缺失: $BIN" >&2; exit 1; }

CONSOLE_USER=$(stat -f%Su /dev/console)
USER_UID=$(id -u "$CONSOLE_USER")
asuser() { launchctl asuser "$USER_UID" sudo -u "$CONSOLE_USER" "$@"; }

asuser "$BIN" --register-input-source || true
asuser "$BIN" --ensure-enabled || true
exit 0
POST
chmod +x "$SCRIPTS_DIR/postinstall"

pkgbuild --root "$OUT_DIR/pkgroot" --scripts "$SCRIPTS_DIR" \
    --identifier "$IDENT" --version "$VERSION" --install-location "/" \
    "$COMPONENT"

productbuild --package "$COMPONENT" \
    --product "$APP_PATH/Contents/Info.plist" \
    "$OUT"

if [[ -n "${DEVELOPER_ID_INSTALLER:-}" ]]; then
    productsign --sign "$DEVELOPER_ID_INSTALLER" "$OUT" "$OUT.signed"
    mv "$OUT.signed" "$OUT"
    if [[ -n "${APPLE_NOTARY_PROFILE:-}" ]]; then
        xcrun notarytool submit "$OUT" --keychain-profile "$APPLE_NOTARY_PROFILE" --wait
        xcrun stapler staple "$OUT"
    fi
fi

/usr/bin/trash "$OUT_DIR/pkgroot" "$SCRIPTS_DIR" "$COMPONENT" 2>/dev/null || true
echo "✓ PKG 打包完成: $OUT"
