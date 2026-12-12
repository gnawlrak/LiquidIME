# 使用 LiquidIME

[项目介绍](../README.md) · [安装指南](INSTALL.md)

## 快捷键

| 按键 | 操作 |
| --- | --- |
| `↓` | 展开候选网格 |
| `↑` | 在网格首行收起候选 |
| `⌥` + `\` | 打开数学符号 |
| `\` | 输入顿号 `、` |
| `⌥N` | 启用 gbrain 后，在组字时预览人名；再按一次恢复 |

## 本地数据与隐私

**云模型和 gbrain 默认关闭。** Rime 用户词库和补充学习记录保存在 `~/Library/Application Support/LiquidIME/`。其中 `personal-ranking.json` 含拼音与已选候选；显式开启 `LIQUID_DEBUG=1` 后，日志也可能含拼音、候选或上文，请勿公开这些文件。

## 可选集成

- **云端模型**：在输入菜单的「云端模型设置…」启用并配置接口。当前拼音、候选和光标前的部分文本可发送给所选服务；API 密钥存于 macOS 钥匙串。仅配置你信任的服务，敏感输入时保持关闭。
- **gbrain**：配置好 `~/.bun/bin/gbrain` 后，运行 `defaults write com.gnawlrak.inputmethod.liquidime LiquidGBrainEnabled -bool true` 开启。启用后会读取人名并与 `liquid/ime-habits` 页面同步选词记录；数据存放范围取决于你配置的 gbrain 服务。
