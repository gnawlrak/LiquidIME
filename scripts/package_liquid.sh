#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product afm-input ${=SWIFT_BUILD_FLAGS:-}

APP="build/LiquidIME.app"
if [[ -d "$APP" ]]; then
    # 旧 build 挪进 /tmp 暂存而非废纸篓:废纸篓会被 LaunchServices 扫描注册,同 bundle id 的
    # 旧图标(旧版「液」512pt)会劫持切输入法弹层的图标解析,表现为 HUD 图标巨大无比
    STAMP="$(date +%Y%m%d-%H%M%S)"
    mkdir -p "/tmp/liquid-build-backup"
    mv "$APP" "/tmp/liquid-build-backup/Liquid-$STAMP.app"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

xcrun strip -S -o "$APP/Contents/MacOS/LiquidInput" .build/release/afm-input
cp Data/char-meta.tsv "$APP/Contents/Resources/char-meta.tsv"
cp Data/lexicon.tsv "$APP/Contents/Resources/lexicon.tsv"
[[ -f Data/ranker-eval.tsv ]] && cp Data/ranker-eval.tsv "$APP/Contents/Resources/ranker-eval.tsv"
[[ -f Data/dict.bin ]] && cp Data/dict.bin "$APP/Contents/Resources/dict.bin"
[[ -f LICENSE ]] && cp LICENSE "$APP/Contents/Resources/LICENSE"
[[ -f THIRD_PARTY.md ]] && cp THIRD_PARTY.md "$APP/Contents/Resources/THIRD_PARTY.md"
[[ -d LICENSES ]] && cp -R LICENSES "$APP/Contents/Resources/LICENSES"
if xcrun -f coremlcompiler >/dev/null 2>&1; then
    xcrun coremlcompiler compile Data/LiquidRanker.mlpackage "$APP/Contents/Resources"
elif [[ -d "/Library/Input Methods/Liquid.app/Contents/Resources/LiquidRanker.mlmodelc" ]]; then
    cp -R "/Library/Input Methods/Liquid.app/Contents/Resources/LiquidRanker.mlmodelc" "$APP/Contents/Resources/"
else
    echo "ERROR: coremlcompiler not found and no precompiled LiquidRanker.mlmodelc available" >&2
    exit 1
fi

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
fi
if [[ -f Data/voice/qwen_asr_server.py ]]; then
    cp Data/voice/qwen_asr_server.py "$APP/Contents/Resources/qwen_asr_server.py"
fi
if [[ -f scripts/setup_qwen_asr.sh ]]; then
    cp scripts/setup_qwen_asr.sh "$APP/Contents/Resources/setup_qwen_asr.sh"
    chmod +x "$APP/Contents/Resources/setup_qwen_asr.sh"
fi
if [[ -f build/icon_16.png ]]; then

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
    if ! iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null; then
        [[ -f "/Library/Input Methods/Liquid.app/Contents/Resources/AppIcon.icns" ]] && \
            cp "/Library/Input Methods/Liquid.app/Contents/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    fi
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
	<key>CFBundleName</key><string>LiquidIME</string>
	<key>CFBundleDisplayName</key><string>LiquidIME</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>0.3.2</string>
	<key>CFBundleVersion</key><string>6</string>
	<key>NSPrincipalClass</key><string>NSApplication</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundleIconName</key><string>AppIcon</string>
	<key>LSBackgroundOnly</key><false/>
	<key>LSUIElement</key><true/>
	<key>TICapsLockLanguageSwitchCapable</key><true/>
	<key>NSContactsUsageDescription</key><string>用于按拼音联想本机通讯录中的联系人姓名（仅在您主动授权后读取，不会上传）。</string>
	<key>NSMicrophoneUsageDescription</key><string>用于采集本地语音输入音频（仅本地识别，不上传录音）。</string>
	<key>NSSpeechRecognitionUsageDescription</key><string>用于调用 macOS 端侧语音识别引擎转写语音。</string>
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

# 统一放开读权限:源码若从 ExFAT 同步到内置盘(rsync -a 保留 700),cp 会把 700 原样带进 bundle;
# 装进 /Library 后是 root:700,输入法进程读不了自己的 librime/词库 → "打不出字",TIS 选中还会报 -50(2027-01-02)
chmod -R a+rX "$APP"

SIGN_ID="${LIQUID_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_ID" ]]; then
    SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk -F'"' '/Developer ID Application|Apple Development|AFM-IME-Dev/{print $2; exit}')"
    [[ -n "$SIGN_ID" ]] || SIGN_ID="-"
fi
find "$APP/Contents/Frameworks" -type f -name "*.dylib" 2>/dev/null | while read -r dylib; do
    codesign --force --sign "$SIGN_ID" --timestamp=none "$dylib"
done
codesign --force --sign "$SIGN_ID" --timestamp=none "$APP"
echo "Built $APP (signed with: $SIGN_ID)"
