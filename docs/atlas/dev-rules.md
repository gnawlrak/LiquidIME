# 开发规则

- 使用 macOS 27 SDK 构建：`zsh scripts/package_liquid.sh`；脚本在签名前剥离调试符号，避免公开包带入本机源码路径，再验证 Info.plist 和 ad-hoc 签名。
- 无头自测使用 `LIQUID_RIME_USER_DIR` 指向临时目录；学习自测自行创建隔离的词库和历史。界面验收使用虚拟屏，不抢物理桌面的前台。
- 不把真实输入、词库、密钥、截图、日志或第三方二进制放进公开快照。新增第三方来源需先查许可并更新 `THIRD_PARTY.md`。
- 安装、更新和删除由系统设置及 Finder 完成；不恢复直接写 HIToolbox、自动注销或移除其他输入法的旧工具。
