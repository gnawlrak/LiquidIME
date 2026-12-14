# 安装 LiquidIME

[项目介绍](../README.md) · [使用指南](USAGE.md)

## 安装预编译版

预编译版适用于 **Apple 芯片**，最低系统版本以对应发布说明为准。v0.2.0 要求 macOS 27。macOS 26 用户可按下方步骤从当前源码构建。发布包需要另行准备 `librime`、Rime 插件和雾凇词库。

1. **安装鼠须管并下载 LiquidIME。** 从[鼠须管发布页](https://github.com/rime/squirrel/releases)安装鼠须管，再从 [LiquidIME 发布页](https://github.com/gnawlrak/LiquidIME/releases/latest)下载并解压 `LiquidIME-*-macos-arm64.zip`。
2. **准备词库。** 在解压后的目录运行 `zsh setup_rime.sh` 下载雾凇拼音。已经为 LiquidIME 准备好词库的用户可跳过。
3. **添加输入源。** 将 `LiquidIME.app` 放入 `~/Library/Input Methods/`，在「系统设置 → 键盘 → 文本输入 → 编辑」添加 LiquidIME 简体拼音。首次安装若未出现在列表中，注销后重新登录。

> [!NOTE]
> 预编译版使用 ad-hoc 签名，未经 Apple 公证。如果 macOS 阻止加载下载的 App，请[从源码本地构建](#从源码构建)，无需关闭 Gatekeeper。

## 更新与卸载

- **更新**：先切到其他输入源，备份旧 App，再替换文件。只保留一份已安装的 App。
- **卸载**：先在系统设置中移除输入源，再把 App 移到废纸篓。本地词库和学习记录会保留。

## 从源码构建

最低部署版本为 macOS 26.0。需要 Swift 6.2 或更高版本，以及已安装的[鼠须管](https://github.com/rime/squirrel/releases)。推荐使用 macOS 27 SDK 构建，生成的同一个 App 可按系统版本选择底栏和云模型接口。使用 26 SDK 构建时固定采用兼容实现。端侧模型版本与支持的语言由当前系统提供。LiquidIME 从鼠须管加载 `librime.1.dylib` 和 Rime 插件，两者的用户词库独立。

在源码仓库根目录运行：

```zsh
zsh scripts/setup_rime.sh
zsh scripts/package_liquid.sh
```

词库脚本将固定版本的雾凇拼音保存到 `~/Library/Application Support/LiquidIME/Shared`，不覆盖已有目录。打包脚本输出 `build/local.*/LiquidIME.app` 并校验 ad-hoc 签名。将构建出的 App 按[安装第 3 步](#安装预编译版)添加到系统。

<details>
<summary>可选：构建部首、笔画和拆字索引</summary>

部首、笔画和拆字浏览需要 `char-meta.tsv`，默认不打包。不提供此文件也能使用拼音、词频候选和表情分类。

```zsh
output_dir="$PWD/build/char-meta"
swift scripts/build_char_meta.swift stroke.dict.yaml radical_pinyin.dict.yaml Unihan_IRGSources.txt "$output_dir"
LIQUID_CHAR_META="$output_dir/char-meta.tsv" zsh scripts/package_liquid.sh
```

将命令中的三个数据文件名替换为实际路径。

</details>

<details>
<summary>开发者自测</summary>

从打包脚本输出的路径运行 `LiquidIME.app/Contents/MacOS/LiquidInput`，可使用 `--rime-selftest`、`--learning-selftest`、`--grid-selftest` 和 `--rime-query nihao`。为 Rime 自测设置 `LIQUID_RIME_USER_DIR` 指向临时目录，避免修改日用词库。未打包 `char-meta.tsv` 时，`--grid-selftest` 的部首、笔画和拆字分类为空。

</details>
