#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product afm-input

APP="build/LiquidIME.app"
if [[ -d "$APP" ]]; then
    # 旧 build 挪进 /tmp 暂存而非废纸篓:废纸篓会被 LaunchServices 扫描注册,同 bundle id 的
    # 旧图标(旧版「液」512pt)会劫持切输入法弹层的图标解析,表现为 HUD 图标巨大无比
    STAMP="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "/tmp/liquid-build-backup"
    mv "$APP" "/tmp/liquid-build-backup/Liquid-$STAMP.app"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/afm-input "$APP/Contents/MacOS/LiquidInput"
cp Data/char-meta.tsv "$APP/Contents/Resources/char-meta.tsv"
cp Data/lexicon.tsv "$APP/Contents/Resources/lexicon.tsv"
cp Data/ranker-eval.tsv "$APP/Contents/Resources/ranker-eval.tsv"
xcrun coremlcompiler compile Data/LiquidRanker.mlpackage "$APP/Contents/Resources"

RIME_SRC="/Library/Input Methods/Squirrel.app/Contents/Frameworks"
[[ -f "$RIME_SRC/librime.1.dylib" ]] || RIME_SRC="Vendor/rime"
mkdir -p "$APP/Contents/Frameworks"
cp "$RIME_SRC/librime.1.dylib" "$APP/Contents/Frameworks/"
if [[ -d "$RIME_SRC/rime-plugins" ]]; then
    cp -R "$RIME_SRC/rime-plugins" "$APP/Contents/Frameworks/"
fi

if [[ -f Data/logo.png ]]; then
    swift scripts/make_icon.swift build >/dev/null
    # 菜单/切换 HUD 图标 = 16pt 单页矢量 PDF(WeType/Squirrel 同款结构):HUD 对 icns/tiff 多表示的
    # 尺寸处理不可靠,大像素页曾被当点数渲染成巨无霸;PDF 是本机实测正常的唯一结构
    cp build/icon.pdf "$APP/Contents/Resources/icon.pdf"
    cp build/menu_icon.pdf "$APP/Contents/Resources/menu_icon.pdf"

    # App 图标 icns 封顶 256px(WeType/Squirrel 同款,NSImage 自然尺寸 128pt)
    ICONSET="build/Liquid.iconset"
    mkdir -p "$ICONSET"
    cp build/icon_16.png "$ICONSET/icon_16x16.png"
    cp build/icon_32.png "$ICONSET/icon_16x16@2x.png"
    cp build/icon_32.png "$ICONSET/icon_32x32.png"
    cp build/icon_64.png "$ICONSET/icon_32x32@2x.png"
    cp build/icon_128.png "$ICONSET/icon_128x128.png"
    cp build/icon_256.png "$ICONSET/icon_128x128@2x.png"
    cp build/icon_256.png "$ICONSET/icon_256x256.png"
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

for lproj in zh-Hans en; do
    mkdir -p "$APP/Contents/Resources/$lproj.lproj"
    cat > "$APP/Contents/Resources/$lproj.lproj/InfoPlist.strings" <<'STRINGS'
"com.gnawlrak.inputmethod.liquidime" = "LiquidIME";
"com.gnawlrak.inputmethod.liquidime.Hans" = "LiquidIME";
STRINGS
done

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
	<key>CFBundleExecutable</key><string>LiquidInput</string>
	<key>CFBundleIdentifier</key><string>com.gnawlrak.inputmethod.liquidime</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>Liquid</string>
	<key>CFBundleDisplayName</key><string>Liquid</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.2.2</string>
	<key>CFBundleVersion</key><string>3</string>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIconName</key><string>AppIcon</string>
	<key>LSBackgroundOnly</key><false/>
	<key>LSUIElement</key><true/>
	<key>TICapsLockLanguageSwitchCapable</key><true/>
	<key>InputMethodConnectionName</key><string>com.gnawlrak.inputmethod.liquidime_Connection</string>
	<key>InputMethodServerControllerClass</key><string>afm_input.InputController</string>
	<key>TISIntendedLanguage</key><string>zh-Hans</string>
	<key>tsInputMethodCharacterRepertoireKey</key><array><string>Hans</string></array>
	<key>tsInputMethodIconFileKey</key><string>menu_icon.pdf</string>
	<key>ComponentInputModeDict</key>
	<dict>
		<key>tsInputModeListKey</key>
		<dict>
			<key>com.gnawlrak.inputmethod.liquidime.Hans</key>
			<dict>
				<key>TISInputSourceID</key><string>com.gnawlrak.inputmethod.liquidime.Hans</string>
				<key>TISIntendedLanguage</key><string>zh-Hans</string>
				<key>tsInputModeMenuIconFileKey</key><string>menu_icon.pdf</string>
				<key>tsInputModeAlternateMenuIconFileKey</key><string>menu_icon.pdf</string>
				<key>tsInputModePaletteIconFileKey</key><string>menu_icon.pdf</string>
				<key>tsInputModeCharacterRepertoireKey</key><array><string>Hans</string></array>
				<key>tsInputModeDefaultStateKey</key><true/>
				<key>tsInputModeIsVisibleKey</key><true/>
				<key>tsInputModeKeyEquivalentModifiersKey</key><integer>4608</integer>
				<key>tsInputModePrimaryInScriptKey</key><true/>
				<key>tsInputModeScriptKey</key><string>smUnicodeScript</string>
			</dict>
		</dict>
		<key>tsVisibleInputModeOrderedArrayKey</key>
		<array><string>com.gnawlrak.inputmethod.liquidime.Hans</string></array>
	</dict>
</dict>
</plist>
PLIST

codesign --force --sign - --timestamp=none "$APP"
echo "Built $APP"
