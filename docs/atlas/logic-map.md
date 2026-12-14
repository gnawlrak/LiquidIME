# 逻辑图

- 按键：`InputController` → Rime 按键/会话 → 候选快照 → 紧凑条或网格 → Rime 选择及上屏。前缀候选只消费匹配的部分。
- 定位：`CandidateWindowController.updateAnchor` 按客户端隔离锚点，过滤零原点/异常尺寸/屏外坐标；同屏突变 >400pt 需二次采样确认。
- 学习：正常选择写 Rime 用户词库；`PersonalRanking` 记录输入与候选、分段选拼词组（`phrases`，退格/Esc/原文上屏作废）及上一上屏词搭配记忆（`collocations`）。gbrain 读写只在明确开启后异步执行。
- 模型：`FMReranker` 在长句（≥7 字母，450ms）做整句预测（`predictSentence`，✦ 插第 2 位，可 `commitFMSentence` 上屏），短词（2–6 字母且有上文，250ms）做候选重排；上文优先 IMK，缺省时被动检查 AX 兜底（不弹窗）。推荐仅在候选标示 `sparkle` 徽标，保留原序号与焦点。
- 安装：用户放置单个 app，并在系统设置添加输入源；运行时只在用户级或系统级安装路径启动 IMK，不写 `com.apple.HIToolbox`。
