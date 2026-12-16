#!/bin/zsh
# setup_rime.sh — 下载或更新雾凇拼音 (iDvel/rime-ice) 共享词库并生成 char-meta.tsv。
# 注意：绝不触碰 ~/Library/Application Support/Liquid（开发日用目录）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TARGET_DIR="$HOME/Library/Application Support/LiquidIME/Rime"
PRIMARY_URL="https://github.com/iDvel/rime-ice/archive/refs/heads/main.tar.gz"
MIRROR_URL="https://ghproxy.net/https://github.com/iDvel/rime-ice/archive/refs/heads/main.tar.gz"
EXPECTED_SHA=""
UPDATE_MODE=0
SKIP_CHAR_META=0

usage() {
    cat <<'EOF'
用法: scripts/setup_rime.sh [选项]

选项:
  --target <dir>       目标 Rime 目录（默认: ~/Library/Application Support/LiquidIME/Rime）
  --update             升级模式：覆盖基础 YAML 与词库文件，保留 *.custom.yaml 与 *.userdb
  --mirror <url>       指定自定义下载镜像 URL
  --sha256 <hash>      校验下载压缩包的 SHA-256
  --skip-char-meta     跳过重新生成 Data/char-meta.tsv
  -h, --help           显示此帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --target)
            TARGET_DIR="$2"
            shift 2
            ;;
        --update)
            UPDATE_MODE=1
            shift
            ;;
        --mirror)
            MIRROR_URL="$2"
            shift 2
            ;;
        --sha256)
            EXPECTED_SHA="$2"
            shift 2
            ;;
        --skip-char-meta)
            SKIP_CHAR_META=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "$TARGET_DIR" in
    *"/Library/Application Support/Liquid"|*"/Library/Application Support/Liquid/"*)
        echo "错误: 拒绝写入日用版目录 $TARGET_DIR" >&2
        exit 1
        ;;
esac

TMP_DIR="$(mktemp -d /tmp/liquidime-rime-setup-XXXXXXXX)"
cleanup() {
    /usr/bin/trash "$TMP_DIR" 2>/dev/null || true
}
trap cleanup EXIT

ARCHIVE="$TMP_DIR/rime-ice.tar.gz"
download_archive() {
    local url="$1"
    echo "== 下载词库: $url =="
    curl -fSL --retry 2 --connect-timeout 15 -o "$ARCHIVE" "$url"
}

if ! download_archive "$PRIMARY_URL"; then
    echo "主源下载失败，尝试镜像: $MIRROR_URL"
    download_archive "$MIRROR_URL"
fi

if [[ -n "$EXPECTED_SHA" ]]; then
    ACTUAL_SHA="$(shasum -a 256 "$ARCHIVE" | awk '{print $1}')"
    if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
        echo "SHA-256 校验失败: expected=$EXPECTED_SHA actual=$ACTUAL_SHA" >&2
        exit 1
    fi
    echo "✓ SHA-256 校验通过: $ACTUAL_SHA"
fi

mkdir -p "$TMP_DIR/src" "$TARGET_DIR"
tar -xzf "$ARCHIVE" -C "$TMP_DIR/src"
EXTRACTED="$(find "$TMP_DIR/src" -mindepth 1 -maxdepth 1 -type d | head -1)"
[[ -d "$EXTRACTED" ]] || { echo "解压失败：未找到词库目录" >&2; exit 1; }

if [[ "$UPDATE_MODE" -eq 1 ]]; then
    rsync -a \
        --exclude='*.custom.yaml' \
        --exclude='*.userdb/' \
        --exclude='build/' \
        "$EXTRACTED/" "$TARGET_DIR/"
    echo "✓ 已升级基础词库到 $TARGET_DIR（保留 custom.yaml 与 userdb）"
else
    rsync -a --ignore-existing "$EXTRACTED/" "$TARGET_DIR/"
    echo "✓ 已初始化词库到 $TARGET_DIR"
fi

if [[ "$SKIP_CHAR_META" -eq 0 && -f "$ROOT_DIR/scripts/build_char_meta.swift" ]]; then
    if [[ -f "$TARGET_DIR/cn_dicts/stroke.dict.yaml" || -f "$HOME/Library/Rime/cn_dicts/stroke.dict.yaml" ]]; then
        echo "== 生成 Data/char-meta.tsv =="
        (cd "$ROOT_DIR" && swift scripts/build_char_meta.swift) || echo "⚠︎ char-meta.tsv 生成跳过（缺少部首/笔画字典）"
    fi
fi

echo "完成。请在新会话或菜单中选择「重新部署 Rime」。"
