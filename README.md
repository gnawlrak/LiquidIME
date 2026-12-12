# LiquidIME

LiquidIME 是 macOS 原生简体拼音输入法。用 Swift、AppKit 和 InputMethodKit 接入系统，候选窗使用原生液态玻璃。拼音转换由 librime 和雾凇拼音负责；支持简拼、中英混打、可展开候选网格、数学符号和本地选词学习。Apple 的端侧 Foundation Models 只推荐已有候选，不影响基础输入。

## 下载预编译版

从 [GitHub Releases](https://github.com/gnawlrak/LiquidIME/releases/latest) 下载 `LiquidIME-*-macos-arm64.zip`。预编译版仅支持 **Apple 芯片、macOS 27 或更新版本**，不需要安装 Xcode。先安装 [鼠须管](https://github.com/rime/squirrel/releases)，解压后在压缩包目录中运行 `zsh setup_rime.sh` 下载雾凇拼音；已准备词库的用户可跳过这一步。然后按下文安装 `LiquidIME.app`。

预编译版使用临时签名（ad-hoc），没有 Apple 公证。macOS 可能阻止加载从浏览器下载的 App；如果无法加载，可以按下文从源码本地构建，不需要关闭 Gatekeeper。

## 从源码构建

需要 macOS 27 或更新版本、支持 macOS 27 SDK 的 Xcode（Swift 6.2 或更新版本），以及从 [Squirrel](https://github.com/rime/squirrel/releases) 安装的鼠须管。LiquidIME 从鼠须管的已安装包加载 `librime.1.dylib` 和 Rime 插件；两个输入法的用户词库独立。

```zsh
zsh scripts/setup_rime.sh
zsh scripts/package_liquid.sh
```

第一条命令从上游获取固定版本的雾凇拼音，保存到 `~/Library/Application Support/LiquidIME/Shared`；已有目录不会被覆盖。第二条命令输出 `build/local.*/LiquidIME.app` 并验证本地临时签名。

## 安装与使用

1. 在 Finder 中把下载或构建出的 `LiquidIME.app` 放到 `~/Library/Input Methods/`，只保留一个安装副本。更新前先切到其他输入源，保留旧 app 备份，再替换文件。
2. 首次安装后若系统未列出输入法，手动注销并重新登录。在「系统设置 → 键盘 → 文本输入 → 编辑」添加「LiquidIME」的简体拼音输入源；不需要用脚本改写系统偏好。
3. 候选条按 `↓` 展开；网格首行按 `↑` 收起。`⌥\` 打开数学符号，单按 `\` 仍输出顿号。

部首、笔画及拆字浏览依赖可选的 `char-meta.tsv`，默认不打包。可用 `swift scripts/build_char_meta.swift <stroke.dict.yaml> <radical_pinyin.dict.yaml> <Unihan_IRGSources.txt> <output directory>` 生成，再用 `LIQUID_CHAR_META=/path/to/char-meta.tsv zsh scripts/package_liquid.sh` 构建。无此文件仍可使用拼音、词频候选和表情分类。

卸载时先在系统设置移除该输入源，再用 Finder 将 app 移到废纸篓。卸载不删除本地词库和学习记录。

## 隐私与可选集成

- 默认不接入云模型或 gbrain。Rime 用户词库和补充学习记录保存在 `~/Library/Application Support/LiquidIME/`；其中 `personal-ranking.json` 含拼音与已选候选，不应上传到仓库。
- Apple Intelligence 可用时可在端侧重排候选；系统模型不可用时仍可输入。详细调试日志须显式设置 `LIQUID_DEBUG=1`，日志可能含拼音、候选或上文，请勿直接分享。
- 从输入菜单的「云端模型设置…」启用并配置接口后，当前拼音、候选和光标前的部分文本可发送给所选服务。API 密钥存于 macOS 钥匙串。仅配置你信任的服务；敏感输入请保持云模型关闭。
- gbrain 为可选扩展，要求 `~/.bun/bin/gbrain` 已配置，并通过 `defaults write com.gnawlrak.inputmethod.liquidime LiquidGBrainEnabled -bool true` 显式开启。启用后会读取人名并与 `liquid/ime-habits` 页面同步选词记录；数据存放范围取决于你配置的 gbrain 服务。组合过程中用 `⌥N` 预览人名，再按恢复。

## 本地验证

从 `scripts/package_liquid.sh` 输出的路径运行 `LiquidIME.app/Contents/MacOS/LiquidInput`，可使用 `--rime-selftest`、`--learning-selftest`、`--grid-selftest` 和 `--rime-query nihao`。为 Rime 自测设置 `LIQUID_RIME_USER_DIR` 指向一个临时目录，避免修改平时使用的词库。`--grid-selftest` 输出分类结果；无元数据时部首、笔画和拆字为空，不代表完整分类已经验收。

## 许可

组合源码采用 [GPL-3.0-only](LICENSE)，保留上游许可和归属。[第三方清单](THIRD_PARTY.md)说明 afm-ime、Squirrel、librime 和词库来源。源码不包含第三方 dylib、下载词库、用户数据或 Apple 资源。项目与 Apple 及各上游项目无隶属关系。
