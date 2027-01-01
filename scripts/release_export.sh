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

VERSION="${1:-0.3.2}"
EXPORT="/tmp/liquid-release-$VERSION"
APP_NAME="LiquidIME"

# ── 排除清单 ──────────────────────────────────────────────────────────
# 独立开发目标 + 休眠功能(计算器/设置中心) + 自测/演示(仅 main.swift CLI 分支引用)
EXCLUDE_DIRS=(
    AFMApp
    CloudModelBench
    DictBench
    DictCompiler
    FMStructBench
    ProviderBench
    Debug
)
EXCLUDE_FILES=(
    AFMInput/MathMode.swift
    AFMInput/PromoLiveDemo.swift
    AFMInput/RankerSelfTest.swift
    AFMInput/IMEBench.swift
    IMECore/CandidateEngine.swift
    IMECore/DictStore.swift
    IMECore/DictFormat.swift
    IMECore/PinyinSegmenter.swift
    IMECore/UserFreq.swift
)
RS=()
for p in "${EXCLUDE_DIRS[@]}"; do RS+=(--exclude="/$p/"); done
for p in "${EXCLUDE_FILES[@]}"; do RS+=(--exclude="/$p"); done

# ── 1) 源码导出 ──────────────────────────────────────────────────────
rm -rf "$EXPORT"
mkdir -p "$EXPORT"
rsync -a "${RS[@]}" Sources/ "$EXPORT/Sources/"
rsync -a --exclude=ranker-eval.tsv --exclude=builtin-user-words.json --exclude=dict.bin \
    --exclude='__pycache__' --exclude='*.pyc' Data/ "$EXPORT/Data/"   # voice 服务跑过会留下带绝对路径的 .pyc
rsync -a Metal "$EXPORT/Metal" 2>/dev/null || true
rsync -a \
    --exclude=admin_copy_liquid.sh \
    --exclude=package.sh \
    --exclude=install.sh \
    --exclude=uninstall.sh \
    --exclude=post-login-check.sh \
    --exclude=debug.sh \
    --exclude=bench_cases.py \
    --exclude=train_ranker.py \
    --exclude=check_daily.mjs \
    --exclude=type_probe.swift \
    --exclude=build_dict.sh \
    --exclude=build_emoji.py \
    scripts/ "$EXPORT/scripts/"
cp README.md LICENSE "$EXPORT/" 2>/dev/null || true
[[ -f THIRD_PARTY.md ]] && cp THIRD_PARTY.md "$EXPORT/"
[[ -d LICENSES ]] && rsync -a LICENSES "$EXPORT/" 2>/dev/null || true
[[ -d Casks ]] && rsync -a Casks "$EXPORT/" 2>/dev/null || true
# 内部 atlas/legacy/screenshots 不随发布导出
mkdir -p "$EXPORT/docs"
rsync -a --exclude=atlas --exclude=legacy --exclude=screenshots docs/ "$EXPORT/docs/" 2>/dev/null || true
[[ -d .github ]] && mkdir -p "$EXPORT/.github" && rsync -a .github/ "$EXPORT/.github/" 2>/dev/null || true

cat > "$EXPORT/Package.swift" <<'PKG'
// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "LiquidIME",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "CRime", path: "Sources/CRime", publicHeadersPath: "include"),
        .target(name: "CRimeStd", path: "Sources/CRimeStd", publicHeadersPath: "include"),
        .target(name: "RimeKit", dependencies: ["CRime"], path: "Sources/RimeKit"),
        .target(name: "IMECore", path: "Sources/IMECore"),
        .executableTarget(
            name: "afm-input",
            dependencies: ["IMECore", "RimeKit", "CRimeStd"],
            path: "Sources/AFMInput",
            swiftSettings: [.define("LIQUID_RELEASE")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
PKG

# ── 1.5) 备份干净发布源码(不含 .build / build / Vendor) ──────────────
mkdir -p "$DEV_ROOT/build/release/source"
rsync -a --delete "$EXPORT/" "$DEV_ROOT/build/release/source/"
if grep -rn "/Users/" "$DEV_ROOT/build/release/source" \
    --exclude="release_export.sh" --exclude="ci.yml" >/dev/null 2>&1; then
    echo "ERROR: release source contains /Users/ path leak" >&2
    grep -rn "/Users/" "$DEV_ROOT/build/release/source" \
        --exclude="release_export.sh" --exclude="ci.yml" >&2 || true
    exit 1
fi

# ── 2) librime 引擎体:本机无 Squirrel,从安装位引擎取(librime + lua/octagram/predict 插件) ──
RIME_LIB_SRC="/Library/Input Methods/Liquid.app/Contents/Frameworks"
if [[ -f "$RIME_LIB_SRC/librime.1.dylib" ]]; then
    mkdir -p "$EXPORT/Vendor/rime"
    cp "$RIME_LIB_SRC/librime.1.dylib" "$EXPORT/Vendor/rime/"
    cp -R "$RIME_LIB_SRC/rime-plugins" "$EXPORT/Vendor/rime/" 2>/dev/null || true
fi

# ── 3) 发布身份替换(独立 bundle id/连接名/显示名/版本) ────────────────
sed -E -i '' \
    -e 's|com\.gnawlrak\.inputmethod\.liquid|com.gnawlrak.inputmethod.liquidime|g' \
    -e 's|build/Liquid\.app|build/LiquidIME.app|g' \
    -e 's|"Liquid"|"LiquidIME"|g' \
    -e 's|<string>Liquid</string>|<string>LiquidIME</string>|g' \
    -e 's|\.\./Vendor/rime|Vendor/rime|g' \
    -e 's|<string>0\.[0-9]+\.[0-9]+</string>|<string>'"$VERSION"'</string>|' \
    "$EXPORT/scripts/package_liquid.sh"

# ── 4) 构建(打包脚本处理 char-meta/lexicon/CoreML 模型/dict.bin 全部资产) ──
cd "$EXPORT"
zsh scripts/package_liquid.sh

# ── 5) 产物回拷开发树并校验 ──────────────────────────────────────────
mkdir -p "$DEV_ROOT/build/release"
APP_PATH="$(ls -d "$EXPORT/build/"*.app 2>/dev/null | head -1)"
rm -rf "$DEV_ROOT/build/release/$APP_NAME.app"
cp -R "$APP_PATH" "$DEV_ROOT/build/release/$APP_NAME.app"
plutil -lint "$DEV_ROOT/build/release/$APP_NAME.app/Contents/Info.plist" >/dev/null
codesign --verify --deep --strict "$DEV_ROOT/build/release/$APP_NAME.app"
if strings "$DEV_ROOT/build/release/$APP_NAME.app/Contents/MacOS/LiquidInput" | grep -q "/Users/"; then
    echo "ERROR: release binary contains /Users/ path leak" >&2
    exit 1
fi
echo "── 完成: $DEV_ROOT/build/release/$APP_NAME.app (v$VERSION, 身份 com.gnawlrak.inputmethod.liquidime)"
echo "── 发布源码: $DEV_ROOT/build/release/source/"
