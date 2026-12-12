# 交接

## 2026-12-13 开源候选

- `LiquidIME-Public` 是公开版源码目录，与本机已安装的 `Liquid.app` 分开。打包不带 Squirrel 二进制、雾凇词库和用户数据。
- 组合源码采用 GPL-3.0-only；保留 Artistic-2.0 和 librime/X11 原始声明。afm-ime 最初导入的提交未记录，不用当前上游 HEAD 代替。
- Release app 已通过构建和 `codesign --verify --deep --strict`。Rime、学习、基础网格自测用隔离词库目录通过；无可选元数据的包未验证部首、笔画或拆字内容。
- `v0.2.0` 的 GitHub Release 提供对应源码和 arm64 ZIP，内含 `LiquidIME.app` 与词库下载脚本。按发布要求使用 ad-hoc 签名，不做 Apple 公证；若下载包无法加载，可从源码本地构建。
- 公共安装路径不再写系统输入源偏好。待在干净 macOS 上验收从浏览器下载到系统收录的完整交互流程。
