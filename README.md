<p align="center">
  <img src="docs/assets/liquidime.svg" width="76" height="76" alt="LiquidIME 水滴图标">
</p>
<h1 align="center">LiquidIME</h1>
<p align="center"><strong>带原生液态玻璃候选窗的 macOS 简体拼音输入法</strong><br>
  Swift · AppKit · InputMethodKit · Rime · 雾凇拼音
</p>
<p align="center">
  <strong><a href="docs/INSTALL.md">下载与安装</a></strong>
  · <a href="docs/USAGE.md">使用指南</a>
</p>

## 功能

- **原生候选窗**：紧凑候选条可以展开为网格，随系统外观调整。
- **雾凇拼音**：由 librime 转换，支持简拼、中英混打和本地选词学习。
- **端侧候选重排**：Apple Foundation Models 只推荐已有候选；系统模型不可用时，照常输入。
- **数学符号**：运算符、希腊字母等可以用快捷键调出并在网格中挑选。
- **本地优先**：云模型和 gbrain 均为可选，默认关闭。

## 许可

组合源码采用 [GPL-3.0-only](LICENSE)，保留上游许可和归属。[第三方清单](THIRD_PARTY.md)说明 afm-ime、Squirrel、librime 和词库来源。源码不包含第三方 dylib、下载词库、用户数据或 Apple 资源。项目与 Apple 及各上游项目无隶属关系。

开发文档见[项目索引](docs/atlas/INDEX.md)。
