#!/bin/zsh
set -euo pipefail

revision=31ab2d1b4d0b12e94ec7346d9994998c4b02ff25
destination=${1:-"$HOME/Library/Application Support/LiquidIME/Shared"}
if [[ -e "$destination" || -L "$destination" ]]; then
    printf 'Refusing to replace %s\n' "$destination" >&2
    exit 1
fi
mkdir -p "${destination:h}"
staging=$(mktemp -d "${destination:h}/.liquid-ice.XXXXXXXX")
curl --fail --location --silent --show-error --connect-timeout 15 --max-time 900 \
    --output "$staging/rime-ice.tar.gz" \
    "https://codeload.github.com/iDvel/rime-ice/tar.gz/$revision"
tar -xzf "$staging/rime-ice.tar.gz" -C "$staging"
test -f "$staging/rime-ice-$revision/rime_ice.schema.yaml"
mv -n "$staging/rime-ice-$revision" "$destination"
printf 'Prepared %s\n' "$destination"
