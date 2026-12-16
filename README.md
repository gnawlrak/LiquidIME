# Liquid

macOS 原生中文输入法：**librime + 雾凇拼音（rime-ice）** 引擎，候选窗使用 Liquid Glass，交互对齐系统简体拼音。纯 Swift / AppKit / SwiftUI，最低部署版本为 macOS 26.0。

## 架构

- **引擎**：`librime 1.17.0`，取自本机 Squirrel 的自包含 `dylib`，通过 `CRimeStd` 调用。
- **方案**：`rime_ice`（雾凇拼音），共享数据来自 `~/Library/Rime`，Liquid 自己的编译缓存和用户词库在 `~/Library/Application Support/Liquid/Rime`。
- **候选**：紧凑条按宽度动态显示 `1...8` 个；展开后按文字宽度流式排成多行，每行 `1...6` 个、行间个数可不同（2 字格最小 62pt，3 字以上最小 110pt），第一排就是原来的候选条，字号和单元格内边距不变。
- **重排动画**：紧凑条与网格共享候选 ID，展开时同一候选从紧凑帧移动到网格帧；超出首排的候选连续下移，不是两块视图交叉淡入淡出。
- **数字列**：网格每个单元格都预留数字位；只有当前选中行显示 `1...列数`，其余行留空但保持对齐。
- **网格分类**：「词频／部首／笔画／表情／拆字」使用 AppKit 原生分段标签控件。按住选中项横拖时，系统滑块放大并折射经过的文字，松手缩回并切换分类；拖出松手取消，不抢输入焦点。人名和数学网格不显示分类条。
- **长句前缀补全**。普通长输入停手约 300ms 后，查询前 1 到 5 个音节的 Rime 候选。如果开头是手选过的短语，停手约 120ms 后优先复查该短语。选「我想去」后，剩余的 `beijingdaxue` 继续保留在组合中。
- **中英混打**：不切输入法直接输入英文段，停手后自动拆出「中文 + 英文」或「英文 + 中文」候选，如 `womenchatgpt → 我们ChatGPT`、`woxihuanyongiphone → 我喜欢用iPhone`、`chatgptzhenhao → ChatGPT真好`；英文段必须精确匹配 Rime 英文候选（另含 app/mac/AI 等短词白名单），避免把拼音误判成英文。
- **学习调频**。数字、点击或移动高亮后确认，都能把这次选择记为这串拼音的首选。再次输入相同全拼或简拼时，词频网格和候选条会优先显示它，空格提交当前高亮。直接用空格接受默认词会累积次数。分段选词按已消费的拼音学习，旧版计数继续有效。
- **gbrain**：人名来自 gbrain 的 `person` 页（120+ 个）。普通输入不混入人名；**输入中按 `⌥N`** 用当前拼音预览人名推荐（再按 `⌥N` 恢复普通候选），无推荐时显示「无推荐」约 0.5 秒后自动恢复；没有输入时按 `⌥N` 进入独立人名搜索，输入全拼/首字母（`zhuqiushi → 朱秋实`、`csy → 陈纾扬sean`）。人名条 `↓`/箭头可展开人名网格，方向键移动、当前行数字选择、点击上屏、`↑` 首行收起。选中习惯先在本地立即生效，3 秒防抖后异步合并写入 gbrain 的 `liquid/ime-habits` 页面，并支持从该页拉回其他设备/agent 的调频。
- **数学符号**：在光标处按 **`⌥\\`** 进入符号模式，再按名称前缀筛选并选号上屏；`↓` 或点右侧箭头展开为 10 列符号网格，直接点击上屏，`↑`/`Esc` 收起。符号条按宽度显示（单字形一行约 10 个，两位数编号已加宽），普通候选仍保持 1-8。`alpha → α`、`Alpha → Α`、`sum → ∑`、`int → ∫`、`le → ≤`、`neq → ≠`、`infty → ∞`、`sqrt → √`、`-> → →`、`iff → ⇔`。单按 `\` 仍是顿号，`Esc` 退出。Rime 原有的 `v` 符号触发也保留。
- **外观**：Liquid Glass 外框 `31pt`、蓝胶囊 `27pt`，左/上/下三边各留 `2pt`；选中色优先宿主 App accent，未定义时走系统“主题色”`NSColor.controlAccentColor`，最终硬回退 `#0091FF`。系统 Color 变更通过 `AppleColorPreferencesChangedNotification` 立即刷新并重绘，不需要重启输入法。
- **AFM3**：仅对长句输入（拼音 ≥ 6 个字母、停手约 450ms）给推荐候选打 `✦` 建议；不重排、不改变当前候选焦点。
- **云端 LLM**：输入菜单 →「云端模型设置…」，支持 OpenAI-compatible / Anthropic Messages；填 Base URL、模型名、API Key（Keychain），可测试连接。云端启用后，2-6 字母简拼把 Rime 全页候选和光标前少量上文发给云端，只让它选一个**已有候选**并置顶为 ✦；不改写候选文字、不生成自由文本，失败直接回 Rime。长句 AFM 也优先走云端。
- **简拼提升**：2-6 字母输入会收集 Rime 全页候选，把当前页外的常用短语/个人选过的词插到条首并选中；`nh → 你好`、`zhs → 这是` 这类输入不再被页内低频候选卡住；短输入隐藏 emoji。

## 已移除

旧 afm-ime 的遗产 UI 已删除：设置中心、剪贴板面板、翻译面板、内联翻译、`AFMSettings.app`、旧 `dict.bin` 和 `builtin-user-words.json`。输入法菜单保留“打开用户目录 / 打开日志目录 / 学习记录 / gbrain 人名刷新 / 云端模型设置”。

## gbrain 集成

- **人名读取**：启动和每 5 分钟异步执行 `gbrain list --type person --limit 500 --json`，按标题生成全拼、英文别名和姓名首字母索引，缓存在 `~/Library/Application Support/Liquid/gbrian-names.json`。菜单里的“gbrain 人名”可手动刷新。
- **人名预览**：已有拼音时按 `⌥N`，候选条临时换成当前拼音的人名推荐，拼音组合保持不变；再按 `⌥N`/`Esc` 恢复。无推荐显示「无推荐」0.5 秒后自动恢复。
- **人名搜索**：没有拼音时按 `⌥N` 进入独立搜索，候选条只显示人名；`Esc`/`⌥N` 退出；数字键、空格或回车选择。
- **人名网格**：人名条 `↓` 或点右侧箭头展开；网格内方向键/当前行数字选择，点击直接上屏，`↑` 在首行收起（`Esc`/`⌥N` 直接退出）。
- **习惯写入**：热路径只写本地 `PersonalRanking`；选中后 3 秒防抖，异步 `get` + 合并 + `put` 到 gbrain 页面 `liquid/ime-habits`，按计数单调合并，不会把已有次数改小。
- **习惯拉回**：启动和每 5 分钟读取该页，把其他设备/agent 写入的计数并回本地。输入法进程不会在按键路径等待 gbrain。
- **简拼提升**：2-6 字母时收集 Rime 全页候选，`CommonPhrases` 先验 + `PersonalRanking` 学习把页外候选拉到条首；选中后仍写入本地/gbrain 习惯。
- **数据位置**：人名缓存 `~/Library/Application Support/Liquid/gbrian-names.json`；习惯页 `gbrain get liquid/ime-habits --content-only`。

## 构建与安装

```sh
cd LiquidIME
scripts/package_liquid.sh   # 产物 build/Liquid.app（约 17MB）
scripts/install_liquid.sh   # 管理员授权后替换 /Library/Input Methods/Liquid.app
```

安装后如菜单栏图标未刷新：`killall TextInputMenuAgent`，或注销重登一次。

## 词库

- 共享源：`~/Library/Rime/cn_dicts`（上游 [iDvel/rime-ice](https://github.com/iDvel/rime-ice)）
- Liquid 编译缓存：`~/Library/Application Support/Liquid/Rime/build/rime_ice.table.bin`
- Liquid 用户词库：`~/Library/Application Support/Liquid/Rime/rime_ice.userdb`
- 每页候选：`~/Library/Application Support/Liquid/Rime/rime_ice.custom.yaml` 中的 `menu/page_size: 8`

更新词库后重启输入法，Rime 会在维护阶段重建 `table.bin`；也可用 `LiquidInput --rime-query <拼音>` 验证新词。

## 自测

```sh
build/Liquid.app/Contents/MacOS/LiquidInput --rime-selftest
build/Liquid.app/Contents/MacOS/LiquidInput --rime-query achazhen
build/Liquid.app/Contents/MacOS/LiquidInput --learning-selftest
build/Liquid.app/Contents/MacOS/LiquidInput --rime-prefixes woxiangqubeijingdaxue
build/Liquid.app/Contents/MacOS/LiquidInput --gbrain-names
build/Liquid.app/Contents/MacOS/LiquidInput --gbrain-match zhuqiushi
build/Liquid.app/Contents/MacOS/LiquidInput --gbrain-sync
```

浮层输入回归（将屏幕名换成实际的 Agent Screen）：

```zsh
CFFIXED_USER_HOME="$(mktemp -d /tmp/liquid-overlay-XXXXXXXX)" \
  LIQUID_RIME_SHARED_DIR="$PWD/../Resources/rime-shared" LIQUID_PREVIEW_SCREEN='Agent Screen 1' \
  build/Liquid.app/Contents/MacOS/LiquidInput --overlay-selftest
```

测试用模拟 IMK 客户端收发按键与预编辑，候选窗绘制在指定虚拟屏；不切换系统输入源，也不打开真实 Spotlight。

## 许可与来源

基于 afm-ime（Artistic License 2.0）改造；Rime 引擎来自 Squirrel；词库来自 rime-ice。旧 AFM 文档保留在 `docs/legacy/README-afm-ime.md`。
