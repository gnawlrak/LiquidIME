# 安装指南

## 1. 系统要求
- macOS 26.0 或更高版本（Apple Silicon）
- 若从源码构建：Xcode / Command Line Tools（Swift 6.2+）

## 2. 安装方式

### 方式 A：安装包或 Homebrew Cask（推荐）
1. 下载 `LiquidIME-<version>.pkg`（或 `.dmg` 拖入 `/Library/Input Methods`），或通过仓库 `Casks/liquidime.rb` 使用 Homebrew Cask 安装。
2. 双击 `.pkg` 按向导完成安装（将安装到 `/Library/Input Methods/LiquidIME.app`）。
3. 如首次安装，在 **系统设置 → 键盘 → 输入法 → 编辑…** 中添加 **LiquidIME**；若列表中暂未出现，注销并重新登录一次即可。

### 方式 B：准备 Rime 词库（首次使用）
如果本机尚未安装雾凇拼音词库，运行：
```zsh
zsh scripts/setup_rime.sh
```
常用参数：
- `--update`：升级基础词库，保留你的 `*.custom.yaml` 与 `*.userdb`
- `--target <dir>`：自定义词库目录（默认为 `~/Library/Application Support/LiquidIME/Rime`）
- `--mirror <url>`：使用自定义下载镜像

### 方式 C：从源码构建
```zsh
swift build -c release --product afm-input
zsh scripts/release_export.sh 0.3.2
```
构建产物位于 `build/release/LiquidIME.app`，也可运行 `zsh scripts/make_pkg.sh` / `zsh scripts/make_dmg.sh` 生成安装包。
