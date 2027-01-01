# LiquidIME

macOS 原生中文输入法：基于 **librime + 雾凇拼音（rime-ice）** 引擎与 Liquid Glass 候选窗，支持流式网格、中英混打、全/双拼切换、隐私边界保护与可选云端/端侧 AI 增强。

- 最低系统版本：macOS 26.0
- 开源协议：`GPL-3.0-only`（详见 [LICENSE](LICENSE) 与 [THIRD_PARTY.md](THIRD_PARTY.md)）
- 安装与词库准备：[docs/INSTALL.md](docs/INSTALL.md)
- 日常使用与快捷键：[docs/USAGE.md](docs/USAGE.md)

## 主要特性
- **Rime 语义核心**：完整支持全拼、小鹤/自然码等双拼方案切换、八股文语言模型与 `simplification` 繁簡切换。
- **Liquid Glass 候选窗**：紧凑条与 1–6 列流式网格平滑重排，支持词频/部首/笔画/表情/拆字分类。
- **中英混打与本地重排**：支持不切输入法直接混输（如 `womenchatgpt → 我们ChatGPT`），内置 Core ML 排序与长句前缀补全。
- **隐私优先的 AI 与上下文增强**：`IsSecureEventInputEnabled()` 密码框硬拦截 + 终端/密码管理器黑名单；支持纯内存窗口/剪贴板热词与按应用（编程/聊天/文档）场景化路由，并可选接入 OpenAI / Anthropic 兼容接口或端侧 Foundation Models。
- **个人词库维护与同步**：支持 `⌃⌫` / `⌥⌫` 忘词、JSON 导入导出，以及 iCloud Drive 跨设备习惯同步。
- **全本地语音输入法（AFM3 驱动）**：基于 macOS 26 端侧 `SpeechAnalyzer` 流式转写与 `SystemLanguageModel`（8192 上下文），支持短按 F5（保留长按 Siri）/ 长按右 Option 光标处实时内联上字与结束原地原子重排，涵盖自动润色、自动排版、实时中⇄英翻译及三层可观测本地自适应学习。
- **数学符号与人名联想**：`⌥\` 快速输入希腊字母与数学符号；`⌥N` 支持自定义词表与已授权通讯录人名检索。

## 快速构建与自测
```zsh
swift build -c release --product afm-input
zsh scripts/release_export.sh 0.3.2
build/release/LiquidIME.app/Contents/MacOS/LiquidInput --privacy-selftest
build/release/LiquidIME.app/Contents/MacOS/LiquidInput --preference-selftest
build/release/LiquidIME.app/Contents/MacOS/LiquidInput --decoder-selftest
```
