#!/bin/zsh
set -euo pipefail
SRC="/Users/gnawlrak/Desktop/mac实用软件/输入法/LiquidIME/build/Liquid.app"
DEST="/Library/Input Methods/Liquid.app"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="/tmp/liquid-app-backup/Liquid-$STAMP.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
mkdir -p /tmp/liquid-app-backup
"$LSREGISTER" -u "$DEST" 2>/dev/null || true
mv "$DEST" "$BACKUP" 2>/dev/null || true
"$LSREGISTER" -u "$BACKUP" 2>/dev/null || true
ditto "$SRC" "$DEST"
chown -R root:wheel "$DEST"
