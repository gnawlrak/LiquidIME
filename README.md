<p align="center">
  <img src="docs/assets/liquidime.svg" width="76" height="76" alt="LiquidIME 水滴图标">
</p>
<h1 align="center">LiquidIME</h1>
<p align="center"><strong>几乎和 macOS 自带拼音一模一样的候选窗</strong><br>
  以 Rime 和雾凇拼音为底座的 macOS 原生简体拼音输入法
</p>
<p align="center">
  <strong><a href="docs/INSTALL.md">下载与安装</a></strong>
  · <a href="docs/USAGE.md">使用指南</a>
</p>

## 复刻 macOS 自带拼音的候选窗

- **原生液态玻璃**：用 AppKit 的 `NSGlassEffectView` 渲染候选窗，复刻系统候选条的圆角、留白和选中胶囊，适配明暗外观与强调色。
- **连贯的展开动画**：紧凑条展开时，已有候选在同一个窗口里移动到网格对应位置，选中胶囊跟着候选一起移动。
- **紧凑的候选排版**：候选数量随文字宽度变化；网格为数字预留位置，切换选中行时文字不会因序号的显隐而挪动。

## 输入体验

- **雾凇拼音**：由 librime 转换，支持简拼、中英混打和本地选词学习。
- **端侧候选重排**：Apple Foundation Models 只推荐已有候选；系统模型不可用时，照常输入。
- **数学符号**：运算符、希腊字母等可以用快捷键调出并在网格中挑选。
- **本地优先**：云模型和 gbrain 均为可选，默认关闭。

## 许可

组合源码采用 [GPL-3.0-only](LICENSE)，保留上游许可和归属。[第三方清单](THIRD_PARTY.md)说明 afm-ime、Squirrel、librime 和词库来源。源码不包含第三方 dylib、下载词库、用户数据或 Apple 资源。项目与 Apple 及各上游项目无隶属关系。

开发文档见[项目索引](docs/atlas/INDEX.md)。
