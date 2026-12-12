# 架构

- [`AFMInput`](../../Sources/AFMInput)：`main.swift` 启动 `IMKServer`，`InputController` 处理组字及候选选择，`CandidateWindow` 和 `GridCategoryStrip` 管理候选界面。
- [`RimeKit`](../../Sources/RimeKit)：`RimeEngine` 管理维护、会话和候选快照。`CRime` 和 `CRimeStd` 分别桥接 librime 的旧 API 和 stdbool API；从单独安装的 Squirrel 动态加载。
- [`IMECore`](../../Sources/IMECore)：应用偏好、端侧模型和显式开启的云模型。云端密钥走 `CloudKeychain`，不写到源码或 app 资源里。
- 词库与本地学习位于 `~/Library/Application Support/LiquidIME`。输入源 ID、用户数据与开发版 `Liquid.app`、上游 AFM 拼音、Squirrel 分开。
- [打包脚本](../../scripts/package_liquid.sh) 构建仅含自家可执行文件、图标和许可的 app；雾凇由 [词库脚本](../../scripts/setup_rime.sh) 单独取得。
