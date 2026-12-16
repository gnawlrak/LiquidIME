#!/bin/zsh
# release_export.sh — 从本地开发树直接导出发布版并构建,取代 LiquidIME-Public 手动同步工作区。
# 开发树 = 唯一源;发布身份/排除清单/版本号全部集中在本脚本。
#
# 用法: scripts/release_export.sh [版本号]        (缺省 0.2.2)
# 产物: build/release/LiquidIME.app + build/release/source/(发布源码,可直接 push gnawlrak/LiquidIME)
#
# 发布身份 = com.gnawlrak.inputmethod.liquidime(独立 bundle id/连接名,与本地开发版互不抢 IMK 连接)
# 排除清单见 EXCLUDE_*;主链路依赖(NeuralRanker/PinyinDecoder/PersonalStore)必须保留,不在清单里。

set -euo pipefail
cd "$(dirname "$0")/.."
DEV_ROOT="$PWD"

VERSION="${1:-0.2.2}"
EXPORT="/tmp/liquid-release-$VERSION"
APP_NAME="LiquidIME"

# ── 排除清单 ──────────────────────────────────────────────────────────
# 独立开发目标 + 休眠功能(计算器/设置中心) + 自测/演示(仅 main.swift CLI 分支引用)
EXCLUDE_DIRS=(
    Sources/AFMApp
    Sources/CloudModelBench
    Sources/DictBench
    Sources/DictCompiler
    Sources/FMStructBench
    Sources/ProviderBench
    Sources/Debug
)
EXCLUDE_FILES=(
    Sources/AFMInput/MathMode.swift
    Sources/AFMInput/PromoLiveDemo.swift
    Sources/AFMInput/LearningSelfTest.swift
    Sources/AFMInput/OverlayInputSelfTest.swift
    Sources/AFMInput/DecoderSelfTest.swift
    Sources/AFMInput/PreferenceSelfTest.swift
    Sources/AFMInput/RankerSelfTest.swift
    Sources/AFMInput/IMEBench.swift
)
RS=()
for p in "${EXCLUDE_DIRS[@]}"; do RS+=(--exclude="$p/"); done
for p in "${EXCLUDE_FILES[@]}"; do RS+=(--exclude="$p"); done

# ── 1) 源码导出 ──────────────────────────────────────────────────────
rm -rf "$EXPORT"
mkdir -p "$EXPORT"
rsync -a "${RS[@]}" Sources/ "$EXPORT/Sources/"
rsync -a Data/ "$EXPORT/Data/"
rsync -a Metal "$EXPORT/Metal" 2>/dev/null || true
rsync -a scripts/ "$EXPORT/scripts/"
cp Package.swift "$EXPORT/Package.swift"
cp README.md LICENSE "$EXPORT/" 2>/dev/null || true
[[ -f THIRD_PARTY.md ]] && cp THIRD_PARTY.md "$EXPORT/"
[[ -d LICENSES ]] && rsync -a LICENSES "$EXPORT/" 2>/dev/null || true
# 内部 atlas(案底/排障笔记)不随发布导出
rsync -a --exclude=atlas docs "$EXPORT/docs" 2>/dev/null || true

# ── 1.5) librime 引擎体:本机无 Squirrel,从安装位引擎取(librime + lua/octagram/predict 插件) ──
RIME_LIB_SRC="/Library/Input Methods/Liquid.app/Contents/Frameworks"
if [[ -f "$RIME_LIB_SRC/librime.1.dylib" ]]; then
    mkdir -p "$EXPORT/Vendor/rime"
    cp "$RIME_LIB_SRC/librime.1.dylib" "$EXPORT/Vendor/rime/"
    cp -R "$RIME_LIB_SRC/rime-plugins" "$EXPORT/Vendor/rime/" 2>/dev/null || true
fi

# ── 2) 发布身份替换(独立 bundle id/连接名/显示名/版本) ────────────────
sed -i '' \
    -e 's|com\.gnawlrak\.inputmethod\.liquid|com.gnawlrak.inputmethod.liquidime|g' \
    -e 's|build/Liquid\.app|build/LiquidIME.app|g' \
    -e 's|"Liquid"|"LiquidIME"|g' \
    -e 's|\.\./Vendor/rime|Vendor/rime|g' \
    -e 's|<string>0\.2\.0</string>|<string>'"$VERSION"'</string>|' \
    "$EXPORT/scripts/package_liquid.sh"
sed -i '' 's|name: "afm-ime"|name: "LiquidIME"|' "$EXPORT/Package.swift"

# ── 3) 构建(打包脚本处理 char-meta/lexicon/CoreML 模型/dict.bin 全部资产) ──
cd "$EXPORT"
zsh scripts/package_liquid.sh

# ── 4) 产物回拷开发树 ────────────────────────────────────────────────
mkdir -p "$DEV_ROOT/build/release"
APP_PATH="$(ls -d "$EXPORT/build/"*.app 2>/dev/null | head -1)"
cp -R "$APP_PATH" "$DEV_ROOT/build/release/$APP_NAME.app"
rsync -a --delete "$EXPORT" "$DEV_ROOT/build/release/source/"
codesign --verify --deep --strict "$DEV_ROOT/build/release/$APP_NAME.app"
echo "── 完成: $DEV_ROOT/build/release/$APP_NAME.app (v$VERSION, 身份 com.gnawlrak.inputmethod.liquidime)"
echo "── 发布源码: $DEV_ROOT/build/release/source/"
