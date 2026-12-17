#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."

SRC="$PWD/build/Liquid.app"
DEST="/Library/Input Methods/Liquid.app"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/tmp/liquid-app-backup/Liquid-$STAMP.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

# 相对日期 lua 部署到 Liquid 用户 Rime 目录(重部署自动加载;仓库留档 Data/rime-lua/)
LUA_DST="$HOME/Library/Application Support/Liquid/Rime/lua"
mkdir -p "$LUA_DST"
cp "$PWD/Data/rime-lua"/*.lua "$LUA_DST/"
RIME_DIR="${LUA_DST:h}"
[[ -e "$RIME_DIR/liquid_daily.dict.yaml" ]] || cp "$PWD/Data/liquid_daily.dict.yaml" "$RIME_DIR/liquid_daily.dict.yaml"
if [[ ! -e "$RIME_DIR/rime_ice.custom.yaml" ]]; then
    if [[ -f "$RIME_DIR/zh-hans-t-essay-bgw.gram" ]]; then
        cp -n "$PWD/Data/rime_ice.custom.yaml" "$RIME_DIR/rime_ice.custom.yaml"
    else
        sed -e '/^  grammar\//d' -e '/^  translator\/contextual_suggestions:/d' "$PWD/Data/rime_ice.custom.yaml" | tee -a "$RIME_DIR/rime_ice.custom.yaml" >/dev/null
    fi
fi
# 自定义短语:用户目录的 custom_phrase.txt 会整体遮蔽 Squirrel 共享目录那份——少了雾凇自带的
# 超级简拼(u→有、i→一、ig→一个、umu→有没有…),这些简拼在 Liquid 里就失效。缺文件则整份拷贝;
# 已有文件缺「噷 hm」签名行则只追加模板里从该行起的雾凇块,保留用户自己的条目(幂等)
CP_DST="$RIME_DIR/custom_phrase.txt"
if [[ ! -e "$CP_DST" ]]; then
    cp "$PWD/Data/custom_phrase.txt" "$CP_DST"
elif ! grep -q $'^噷\thm$' "$CP_DST"; then
    sed -n $'/^噷\thm$/,$p' "$PWD/Data/custom_phrase.txt" >> "$CP_DST"
fi

osascript -e "do shell script \"/bin/mkdir -p '/tmp/liquid-app-backup' && '$LSREGISTER' -u '$DEST' 2>/dev/null || true; /bin/mv '$DEST' '$BACKUP' 2>/dev/null || true; '$LSREGISTER' -u '$BACKUP' 2>/dev/null || true; /usr/bin/ditto '$SRC' '$DEST' && /usr/sbin/chown -R root:wheel '$DEST'\" with administrator privileges"

"$LSREGISTER" -f "$DEST"
"$LSREGISTER" -u "$BACKUP" 2>/dev/null || true
# 源 build.app 也带同一个 bundle id；不注销会被 LaunchServices 选中，出现两个候选窗
"$LSREGISTER" -u "$SRC" 2>/dev/null || true
# 换盘后显式启动安装位，避免 launchd 继续用备份路径里的旧二进制
pkill -x LiquidInput 2>/dev/null || true
open -g "$DEST"
sleep 1
if PID=$(pgrep -x LiquidInput | head -1); then
    if ! lsof -p "$PID" 2>/dev/null | grep -q "$DEST/Contents/MacOS/LiquidInput"; then
        echo "WARN: running LiquidInput is not from $DEST, relaunching"
        kill "$PID" 2>/dev/null || true
        sleep 1
        open -g "$DEST"
    fi
fi
# 引擎是选中输入源:pkill 会让系统回落到别的源(ABC/SCIM),重启后必须切回来,否则"打不出中文"
"$DEST/Contents/MacOS/LiquidInput" --select-input-source >/dev/null 2>&1 || true
echo "Installed $DEST"
