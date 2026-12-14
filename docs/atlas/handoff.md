# 交接

## 2026-12-14 功能同步（来自开发版）

- 同步内容：候选窗按客户端锚点隔离与光标防跳变过滤（`CandidateWindow.swift`、`OverlayInputSelfTest.swift`）；个人词组学习与搭配记忆（`PersonalRanking.swift`，保留 `LiquidIME/personal-ranking.json`）；`InputController.swift` 统一长句整句预测/短词重排、`sparkle` 徽标原位展示及被动 AX 上文兜底（保留 `GbrianSync.isEnabled` 开关与 `LiquidIME` 路径/日志隔离）。
- 验证：`zsh scripts/package_liquid.sh` 构建与 `plutil -lint` / `codesign --verify --deep --strict` 通过，`strings` 未发现 `/Users/` 路径泄露。因本机未安装 `Squirrel.app`（缺少其 `Frameworks/librime.1.dylib`）且未启用虚拟屏工具，`--rime-selftest` / `--learning-selftest` / `--grid-selftest` 未能初始化 Rime，`--overlay-selftest` 待在已装 Squirrel 的环境补跑。

## v0.2.1 发布准备

版本号 0.2.1，构建号 4。归档包含 App、词库准备脚本、安装与使用说明和许可。发布说明位于 `docs/releases/v0.2.1.md`。最低系统 26.0，macOS 26 真机效果仍待验证。

## 2026-12-14 兼容构建

源码与打包清单已将最低版本设为 26.0。公开包通过签名和最低版本检查。两条底栏交互路径在 macOS 27.3 虚拟屏验证，两个云端协议均通过回环测试。macOS 26 真机显示和端侧模型仍待验证。

## 2026-12-13 开源候选

- `LiquidIME-Public` 是公开版源码目录，与本机已安装的 `Liquid.app` 分开。打包不带 Squirrel 二进制、雾凇词库和用户数据。
- 组合源码采用 GPL-3.0-only；保留 Artistic-2.0 和 librime/X11 原始声明。afm-ime 最初导入的提交未记录，不用当前上游 HEAD 代替。
- Release app 已通过构建和 `codesign --verify --deep --strict`。Rime、学习、基础网格自测用隔离词库目录通过；无可选元数据的包未验证部首、笔画或拆字内容。
- `v0.2.0` 的 GitHub Release 提供对应源码和 arm64 ZIP，内含 `LiquidIME.app` 与词库下载脚本。按发布要求使用 ad-hoc 签名，不做 Apple 公证；若下载包无法加载，可从源码本地构建。
- 公共安装路径不再写系统输入源偏好。待在干净 macOS 上验收从浏览器下载到系统收录的完整交互流程。
