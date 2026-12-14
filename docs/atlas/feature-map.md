# 功能图

| 功能 | 实现 | 验证 |
| --- | --- | --- |
| 雾凇拼音、分段组字 | `InputController`、`RimeEngine` | `--rime-selftest`、`--rime-query nihao` |
| 展开网格、分类、数学符号 | `CandidateWindow`、`GridCategoryStrip`、`CharMetaStore`、`MathSymbols` | `--grid-selftest`、`--overlay-selftest`（含防跳变与客户端锚点隔离） |
| 本地学习 | `PersonalRanking`（计数、词组学习、搭配记忆）与 Rime 用户词库 | `--learning-selftest` |
| 端侧/可选云模型 | `FMReranker`、`CloudProvider`、`CloudSettings` | 需相应模型或测试服务 |
| 可选 gbrain 人名与学习 | `GbrianBridge`、`InputController` 的 `⌥N` 分支 | 只用隔离的合成数据和测试服务 |
