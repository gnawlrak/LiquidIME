import AppKit
import QuartzCore
import SwiftUI
import IMECore

// MARK: - 候选条 SwiftUI 视图(参考 macOS 26 候选窗样式)
//
// 三种展示态:
//  - 候选条(默认): 恒显前 8 个候选(无滑动窗口),←→ 移动选中,越过第 8 个由控制器直接展开网格;
//    选中态 = 透明液态玻璃水滴(Kyant0 AndroidLiquidGlass LiquidBottomTabs 同款思路):
//    折射 = Metal lens(DropletLens.metal,AGSL lens 逐行移植)作用于幽灵行快照(强调色层),
//    水滴本体 = 玻璃胶囊,按住可拖,松手吸附上屏;按压鼓起/松开回弹/抓取游动走贝塞尔过冲动画
//  - 网格(↓ 展开): 8 列 × ScrollView 滚动(滚轮/滚动条),移回首行(前 8 个)自动收起
//  - 内联翻译(⌃F): 单行显示当前高亮候选的译文,空格上屏
// 注意: 不用 @State/@StateObject 等宏属性包装器(CLT 无 SwiftUIMacros 插件);
// 水滴几何/渲染状态全在 CandidateDropletModel(@Published 非宏,视图直写局部刷新)。

struct CandidateItem: Identifiable, Equatable {
    var id: Int { index }
    let index: Int      // 全局下标(跨窗口连续)
    let text: String
    let isAI: Bool
    var label: Int? = nil // 网格态当前行显示的 1-6 序号(其他行不显示)
    var detail: String? = nil // 分类详情：部首字形 / N画 / 拆字码
    var groupLabel: String? = nil // 部首/笔画分组：组内第一项携带
    var isPlaceholder: Bool = false // 人名模式“无推荐”提示，不参与选择
}

struct CandidatePanelLayout: Equatable {
    static let preferredWidth: CGFloat = 396
    static let insetH: CGFloat = 2
    static let insetV: CGFloat = 1
    static let visibleRows = 5
    static let rowPitch: CGFloat = 29
    static let gridHeight = CGFloat(visibleRows) * rowPitch - 1
    static let categoryPillHeight: CGFloat = 22
    static let categoryInset: CGFloat = 3
    static let dividerHeight: CGFloat = 1

    var width = Self.preferredWidth
    var fontSize = UserPrefs.candidateFontSize
    var hasCategoryFooter = true

    var footerHeight: CGFloat {
        hasCategoryFooter ? Self.categoryPillHeight + 2 * Self.categoryInset - Self.insetV : 39
    }
    var sectionSpacing: CGFloat { hasCategoryFooter ? 2 : 4 }
    var expandedContentHeight: CGFloat { Self.gridHeight + sectionSpacing + Self.dividerHeight + footerHeight }
    var barHeight: CGFloat { max(Self.rowPitch, CGFloat(fontSize) + 6) }
    var compactHeight: CGFloat { barHeight + 2 * Self.insetV }
    // 展开态 = 网格段替换条行(不另留一条常驻条行——所有展开态调用方 renderGrid/renderNameGrid/
    // renderSymbolGrid 传的 barItems 都是空);网格各行(含首行)一律用网格自己的等宽排法。
    // 2026-12-24 试过「词频网格首行按候选条排法」(为了让展开瞬间词不换位),用户否决:这等于锁死了
    // 同一输入在任何状态下首行的排列紧密度——不要为了过渡去动静止态的排布(开关 InputController.gridBarFirstRow)
    var expandedHeight: CGFloat { expandedContentHeight + 2 * Self.insetV }
    var disclosureHeight: CGFloat { max(0, expandedHeight - compactHeight) }
    var fullHeight: CGFloat { expandedHeight }
}

/// 展开/收起进度的时间与曲线(纯函数,自测可直接钉数值)。
enum DisclosureCurve {
    /// 时长是弹簧"落定"的总长;首次到位约在时长的 47%(展开 ~0.13s、收起 ~0.12s),其后是落定
    static let expandDuration: CFTimeInterval = 0.28
    static let collapseDuration: CFTimeInterval = 0.26
    /// 阻尼比 0.78:展开带 ~2% 过冲(长高一点再回落 = 弹簧的落定感);收起由 advanceDisclosure
    /// 在首次落到 0 时截停(窗口不能比紧凑条更矮),保留同样的柔起步与软着陆
    static let damping: Double = 0.78
    /// 过冲峰值落在时长的这一比例处
    static let peakAt: Double = 0.6

    /// 【未接线】条与整板不同侧(条在行下、整板翻到行上)的两段式过渡:2026-12-24 装机后被用户否决
    /// (「更差了…回退」),不同侧过渡回到与同侧相同的弹簧和时长(见 Placement.visibleFrame)。
    /// 下面的时长、两条曲线、flipDisclosureFrame 与自测断言保留;恢复时要把 setExpanded 的时长、
    /// advanceDisclosure 的 easedProgress/过冲阈值、visibleFrame 的几何三处一起接回。
    /// 设计意图:过渡分两段,比同侧略长——平移段要让眼睛跟得上"候选条整体滑上去"，
    /// 不能像单段插值那样 130ms 闪现(2026-12-24「跳」)
    static let flipExpandDuration: CFTimeInterval = 0.32
    static let flipCollapseDuration: CFTimeInterval = 0.30
    /// 不同侧过渡里 reveal 的分配:前 flipSlideShare = 窗口保持一行高整体平移,其余 = 锚定顶边长高
    static let flipSlideShare: Double = 0.5
    /// 展开:平移段占时长的比例,其余给长高段
    static let flipExpandSlideTimeShare: Double = 0.54
    /// 收起:先把长高段收回(占这个比例),再让剩下的一行平移回条位
    static let flipCollapseFoldTimeShare: Double = 0.45

    /// 按剩余行程缩放时长,避免中途反转时慢吞吞爬半程
    static func duration(for distance: Double, expanding: Bool, flipsSide: Bool = false) -> CFTimeInterval {
        let base = flipsSide ? (expanding ? flipExpandDuration : flipCollapseDuration)
                             : (expanding ? expandDuration : collapseDuration)
        return base * max(0.35, min(1.0, distance))
    }

    private static func smoothstep(_ u: Double) -> Double {
        let t = min(1, max(0, u))
        return t * t * (3 - 2 * t)
    }

    /// 不同侧展开:先整体平移(smoothstep,柔起柔收),到点后长高段沿用弹簧(轻微过冲落定)。
    /// 两段衔接处速度都为 0,不会平移还没停就开始长
    static func flipEase(_ time: Double) -> Double {
        let t = min(1, max(0, time))
        if t < flipExpandSlideTimeShare {
            return flipSlideShare * smoothstep(t / flipExpandSlideTimeShare)
        }
        return flipSlideShare + (1 - flipSlideShare)
            * ease((t - flipExpandSlideTimeShare) / (1 - flipExpandSlideTimeShare))
    }

    /// 不同侧收起:先把长高段收回(1.5 次幂 ease-out:起步即动、越收越慢),再让这一行滑回条位
    /// (smoothstep,柔起柔收)。不能用 flipEase 倒放——弹簧落定尾巴倒过来是开头几帧几乎不动;
    /// 也不能照搬弹簧镜像——首段会拖一条 80ms 的落定尾巴,收完停一下才滑
    static func flipCollapseEase(_ time: Double) -> Double {
        let t = min(1, max(0, time))
        if t < flipCollapseFoldTimeShare {
            let u = min(1, t / flipCollapseFoldTimeShare)
            return flipSlideShare + (1 - flipSlideShare) * pow(1 - u, 1.5)
        }
        return flipSlideShare
            * (1 - smoothstep((t - flipCollapseFoldTimeShare) / (1 - flipCollapseFoldTimeShare)))
    }

    /// advanceDisclosure 用的归一化进度(0 = 动画起点,1 = 终点,通用式 reveal = from + (to − from) × 进度)。
    /// 不同侧的两条曲线按"绝对 reveal"定义,收起方向要取反
    static func easedProgress(_ time: Double, expanding: Bool, flipsSide: Bool) -> Double {
        guard flipsSide else { return ease(time) }
        return expanding ? flipEase(time) : 1 - flipCollapseEase(time)
    }

    /// 归一化进度。start 为 nil 时以 now - clampedStep 起跑并回写——动画时钟在 displayLink
    /// 首次回调才起步,避免主线程布局新网格的 25–80ms 卡顿把首帧吃掉,同时首帧直接推进
    /// 最多一帧(≤1/60s),不浪费整帧停在 0。
    static func progress(start: inout CFTimeInterval?, now: CFTimeInterval,
                         duration: CFTimeInterval,
                         initialStep: CFTimeInterval = 0) -> Double {
        guard duration > 0 else {
            if start == nil { start = now }
            return 1
        }
        if start == nil {
            let clampedStep = min(max(0, initialStep), 1.0 / 60.0)
            start = now - clampedStep
        }
        return min(1, max(0, (now - start!) / duration))
    }

    /// 阻尼弹簧的阶跃响应:静止柔起步 → 中段最快 → 软着陆 → 轻微过冲 → 落定。
    /// 2026-12-24 用户:「展开收起太线性不自然」——此前的二次 ease-out 首帧即最高速、之后一路
    /// 匀减速,60Hz 下十来帧看着像匀速;弹簧有柔-快-柔的速度变化。端点恒为精确的 0 / 1
    static func ease(_ time: Double) -> Double {
        let t = min(1, max(0, time))
        if t <= 0 { return 0 }
        if t >= 1 { return 1 }
        let damped = Double.pi / peakAt
        let natural = damped / (1 - damping * damping).squareRoot()
        let decay = damping * natural
        let phase = damped * t
        return 1 - exp(-decay * t) * (cos(phase) + (decay / damped) * sin(phase))
    }

    /// 剩余位移不足半像素 = 视觉上已落定。overshootPending:展开的过冲还没走完(曲线刚越过目标
    /// 半像素内)——此时不能判落定,否则弹簧的"长过头再回落"永远播不出来
    static func settled(remaining: Double, distance: Double, overshootPending: Bool = false) -> Bool {
        !overshootPending && remaining * distance < 0.5
    }
}

enum CandidateBarMetrics {
    static let maxItems = 8
    static let chevronReserve: CGFloat = 34

    static func availableWidth(for panelWidth: CGFloat) -> CGFloat {
        max(0, panelWidth - 2 * CandidatePanelLayout.insetH - chevronReserve)
    }

    /// 按当前字号估算候选条能完整放下几个词；长词自然少、短词自然多。
    static func fittingCount(_ items: [CandidateItem], width: CGFloat, fontSize: Int,
                             itemLimit: Int = maxItems,
                             cellPadding: CGFloat = 5) -> Int {
        guard !items.isEmpty else { return 0 }
        let available = availableWidth(for: width)
        let numberWidth: CGFloat = items.count > 9 ? 11 : 8
        let regularFont = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold)
        var used: CGFloat = 0
        var count = 0
        for item in items.prefix(itemLimit) {
            let font = count == 0 ? boldFont : regularFont
            let textWidth = (item.text as NSString).size(withAttributes: [.font: font]).width
            let next = used + (count == 0 ? 0 : 1)
                + textWidth + numberWidth + 2 + cellPadding * 2 + 0.5
            if next > available { break }
            used = next
            count += 1
        }
        return max(count, 1)
    }
}

enum CandidateFlowLayout {
    static let chrome: CGFloat = 8 + 1 + 10

    static func cellWidth(for textWidth: CGFloat, minimumCellWidth: CGFloat? = nil,
                          numberSlotWidth: CGFloat = 8) -> CGFloat {
        if let minimumCellWidth {
            return max(textWidth + numberSlotWidth + 11, minimumCellWidth)
        }
        let minimum: CGFloat = textWidth > 40 ? 110 : 62
        return max(textWidth + numberSlotWidth + 11, minimum)
    }

    static func rows(textWidths: [CGFloat], contentWidth: CGFloat,
                     maxPerRow: Int = 6, spacing: CGFloat = 1,
                     minimumCellWidth: CGFloat? = nil,
                     numberSlotWidth: CGFloat = 8) -> [[Int]] {
        guard !textWidths.isEmpty else { return [] }
        var rows: [[Int]] = []
        var current: [Int] = []
        var used: CGFloat = 0
        for index in textWidths.indices {
            let width = cellWidth(
                for: max(1, textWidths[index]), minimumCellWidth: minimumCellWidth,
                numberSlotWidth: numberSlotWidth)
            var next = used + (current.isEmpty ? 0 : spacing) + width
            if !current.isEmpty && (next > contentWidth || current.count >= maxPerRow) {
                rows.append(current)
                current = []
                used = 0
                next = width
            }
            current.append(index)
            used = next
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }

    static func gridTextWidth(_ text: String, fontSize: Int) -> CGFloat {
        (text as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(fontSize))
        ]).width
    }

    /// 候选条显示得下几个词——按候选条自己的列表算(列表长度影响 fittingCount 的编号槽宽度,
    /// 所以不能用网格列表代替)。InputController 用它定词频网格首行的个数并传给视图
    static func barRowCount(texts: [String], fontSize: Int, contentWidth: CGFloat) -> Int {
        let items = texts.enumerated().map {
            CandidateItem(index: $0.offset, text: $0.element, isAI: false)
        }
        return CandidateBarMetrics.fittingCount(
            items, width: contentWidth + 2 * CandidatePanelLayout.insetH, fontSize: fontSize)
    }

    /// 候选条单格宽度,与 CandidateCell 条态布局同式(编号槽 8 + 间距 2 + 文字 + 左右内边距 5):
    /// 网格首行按它排,词的横坐标才与紧凑条逐格对齐(网格行首多 1pt 内边距正好抵掉编号间距少 1pt)
    static func barCellWidth(for text: String, fontSize: Int, bold: Bool) -> CGFloat {
        let font = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: bold ? .semibold : .regular)
        return (text as NSString).size(withAttributes: [.font: font]).width + 20
    }

    static func gridCellWidth(for text: String, fontSize: Int, contentWidth: CGFloat,
                              grouped: Bool, minimumCellWidth: CGFloat?,
                              numberSlotWidth: CGFloat,
                              barLayout: Bool = false) -> CGFloat {
        if barLayout {
            return barCellWidth(for: text, fontSize: fontSize, bold: false)
        }
        let maxCellWidth = max(80, contentWidth - (grouped ? 54 : 0) - 2)
        return min(
            cellWidth(for: gridTextWidth(text, fontSize: fontSize),
                      minimumCellWidth: minimumCellWidth,
                      numberSlotWidth: numberSlotWidth),
            maxCellWidth
        )
    }

    private static func flowItems(_ chunk: [CandidateItem], fontSize: Int,
                                  contentWidth: CGFloat, grouped: Bool,
                                  maxPerRow: Int, minimumCellWidth: CGFloat?,
                                  numberSlotWidth: CGFloat) -> [[CandidateItem]] {
        let widths = chunk.map { gridTextWidth($0.text, fontSize: fontSize) }
        let available = max(80, contentWidth - (grouped ? 54 : 0))
        let rowIndices = rows(
            textWidths: widths, contentWidth: available,
            maxPerRow: grouped ? 5 : max(1, min(10, maxPerRow)),
            minimumCellWidth: minimumCellWidth,
            numberSlotWidth: numberSlotWidth)
        return rowIndices.map { indices in indices.map { chunk[$0] } }
    }

    /// barFirstRowCount > 0:非分组网格的首行是候选条那一行——前这么多格按候选条排法(格宽 = 条态格宽),
    /// 其余行照常等宽列——展开前后首行的词不换位。个数由调用方按候选条自己的列表算好传入
    static func gridRows(items: [CandidateItem], fontSize: Int, contentWidth: CGFloat,
                         grouped: Bool, maxPerRow: Int, minimumCellWidth: CGFloat?,
                         numberSlotWidth: CGFloat,
                         barFirstRowCount: Int = 0) -> [[CandidateItem]] {
        guard grouped else {
            if barFirstRowCount > 0 {
                let count = min(items.count, barFirstRowCount)
                guard count > 0 else { return [] }
                let rest = Array(items.dropFirst(count))
                return [Array(items.prefix(count))] + flowItems(
                    rest, fontSize: fontSize, contentWidth: contentWidth,
                    grouped: false, maxPerRow: maxPerRow,
                    minimumCellWidth: minimumCellWidth,
                    numberSlotWidth: numberSlotWidth)
            }
            return flowItems(items, fontSize: fontSize, contentWidth: contentWidth,
                             grouped: false, maxPerRow: maxPerRow,
                             minimumCellWidth: minimumCellWidth,
                             numberSlotWidth: numberSlotWidth)
        }
        var result: [[CandidateItem]] = []
        var chunk: [CandidateItem] = []
        for item in items {
            if item.groupLabel != nil, !chunk.isEmpty {
                result.append(contentsOf: flowItems(
                    chunk, fontSize: fontSize, contentWidth: contentWidth,
                    grouped: true, maxPerRow: maxPerRow,
                    minimumCellWidth: minimumCellWidth,
                    numberSlotWidth: numberSlotWidth))
                chunk = []
            }
            chunk.append(item)
        }
        if !chunk.isEmpty {
            result.append(contentsOf: flowItems(
                chunk, fontSize: fontSize, contentWidth: contentWidth,
                grouped: true, maxPerRow: maxPerRow,
                minimumCellWidth: minimumCellWidth,
                numberSlotWidth: numberSlotWidth))
        }
        return result
    }

    static func selectedGridCellRect(in rows: [[CandidateItem]], selectedIndex: Int,
                                       fontSize: Int, contentWidth: CGFloat,
                                       grouped: Bool, minimumCellWidth: CGFloat?,
                                       numberSlotWidth: CGFloat,
                                       barFirstRowCount: Int = 0,
                                       rowPitch: CGFloat = CandidatePanelLayout.rowPitch) -> CGRect? {
        guard selectedIndex >= 0 else { return nil }
        for (rowIndex, row) in rows.enumerated() {
            var x: CGFloat = grouped ? 54 : 1
            let y: CGFloat = 1 + CGFloat(rowIndex) * rowPitch
            let barLayout = barFirstRowCount > 0 && !grouped && rowIndex == 0
            for item in row {
                let width = gridCellWidth(
                    for: item.text, fontSize: fontSize, contentWidth: contentWidth,
                    grouped: grouped, minimumCellWidth: minimumCellWidth,
                    numberSlotWidth: numberSlotWidth, barLayout: barLayout)
                if item.index == selectedIndex {
                    // 首行(候选条排法)的胶囊高度跟条态内联胶囊一致(文字行高 + 上下 4pt),展开前后选中框不变样
                    return barLayout
                        ? CGRect(x: x, y: y + 1.5, width: width, height: (CGFloat(fontSize) * 1.215 + 8).rounded())
                        : CGRect(x: x, y: y, width: width, height: 28)
                }
                x += width + 1
            }
        }
        return nil
    }
}

/// 水滴几何与渲染模型(视图直写 @Published 局部刷新,不经 props 每帧往返 InputController)。
/// frames = 各候选 cell frame("candBar" 坐标,点;OnGeometryChange 回写);
/// 拖拽双模式(门控 UserPrefs.dropletFixedLens,beginDrag 时快照):
///  - 默认:水滴在条内滑动(钳制在可见 8 个内,bar 不动)——rootView 重建会中断进行中的手势;
///  - 固定透镜(测试):水滴钉在屏幕抓取点(D0 恒定),整条 bar(玻璃+字刚体)随手指平移,
///    拖拽期局部窗口 dragWindowStart 随锚点滑移并用精确词宽补偿面板位置(hop),字在屏幕上冻结。
final class CandidateDropletModel: ObservableObject {
    /// 单例(面板/覆盖层/控制器多视图引用同一份几何与折射输出)
    static let shared = CandidateDropletModel()

    // 布局输入(show 时由控制器更新)
    private(set) var itemCount = 0
    private(set) var barGlassHeight: CGFloat = 44 // 玻璃条高度(点)
    private(set) var selectedIndex = 0
    @Published var items: [CandidateItem] = []    // 幽灵折射层的内容源(overlay 渲染)
    var onDrop: ((Double) -> Void)?               // 松手:连续全局下标 → 吸附上屏
    var onPanelShift: ((CGFloat) -> Void)?        // 固定透镜拖拽:面板(整条 bar)原点平移(控制器执行)

    // 面板几何基准(show/shiftPanel 时由控制器回写;固定透镜拖拽的平移基准)
    private(set) var panelOriginX: CGFloat = 0

    // 几何输入(cell frame 回写)
    @Published var frames: [Int: CGRect] = [:]
    @Published var rowFrame: CGRect = .null       // cells HStack frame(同坐标)

    // 交互态
    @Published var dragFraction: Double? = nil    // 拖拽中的连续全局下标(nil = 非拖拽)
    @Published var press: Double = 0              // 按压进度 0-1
    @Published var velocity: Double = 0           // 平滑拖拽速度(归一,驱动挤压拉伸)
    /// 固定透镜拖拽中的局部窗口起点(barView/幽灵行拖拽期间用它渲染;拖拽结束归零)
    @Published var dragWindowStart = 0
    /// 是否处于固定透镜拖拽中(门控在 beginDrag 时快照,手势内恒定)
    var fixedLensDragging: Bool { dragFraction != nil && fixedLens }
    private var fixedLens = false                 // 门控快照
    private var D0: CGFloat = 0                   // 水滴屏幕 x(抓取时确定,拖拽期间恒定)
    private var P0: CGFloat = 0                   // 抓取时面板原点 x
    private var hop: CGFloat = 0                  // 窗口滑移的面板补偿累计(精确词宽;保证词屏幕冻结)
    private var avgPitch: CGFloat = 60            // 平均格宽(锚点粗定位回退;精确锚点走 frames 扫描)
    private var grabFrames: [Int: CGRect] = [:]   // 抓取时 cell frame 快照(窗口滑移补偿用精确词宽)
    private var pinnedFrame: CGRect?              // 水滴静止 frame(candBar 坐标;拖拽中随面板平移更新)

    // 产出(overlay 直接渲染)
    @Published var blobFrame: CGRect? = nil       // 水滴最终 frame(含缩放/挤压)
    @Published var cellFrame: CGRect? = nil       // 选中格原始 frame(网格态幽灵字对齐用)
    /// 翻译/占位等非候选形态:水滴整体隐藏(网格态保留水滴作选中指示)
    var suppressed = false
    /// 网格态: 水滴贴合选中格(尺寸/定位不同于条态),几何按全量 frame 查找
    var gridMode = false
    /// 网格滚动位置(ScrollPosition 按偏移驱动,绕开 scrollTo 对 Grid 内容的空操作;
    /// CLT 禁 @State,持久宿主放本模型)。
    /// 【必须 @Published】scrollTo 只改这个属性本身,不发布变更 SwiftUI 永远不会重渲染应用它——
    /// 指令会躺到下一次按键的无关重渲染时才被捎带执行(表现=跟随永远慢一拍,再按一下动两排)
    @Published var gridScrollPosition = ScrollPosition()
    /// 网格当前滚动到的顶行(边缘跟随计算用;滚轮自由滚动时不追踪,选中移动时公式自校正)
    var gridTopRow = 0
    /// 网格行距(格高 28 钉死 + Grid 垂直间距 1;滚动偏移与视口高度都按它闭合,单一来源在模型,
    /// 补发滚动时 recompute 也要用)
    let gridRowPitch = CandidatePanelLayout.rowPitch
    /// 滚动跟随指令的有效期: 窗口内若发现选中格仍在视口外(指令被视图更新竞态吞掉),recompute 里补发
    var gridFollowUntil = Date.distantPast
    /// 网格滚动视口 frame(candBar 坐标;滚动帧间竞态时水滴钳回视口防跳出候选框)
    var gridViewport: CGRect? = nil

    func applyLayout(items: [CandidateItem], barGlassHeight: CGFloat, selectedIndex: Int, expanded: Bool) {
        self.items = items
        self.itemCount = items.count
        self.barGlassHeight = barGlassHeight
        self.selectedIndex = selectedIndex
        gridMode = expanded
        recompute()
    }

    func setSelectedIndex(_ idx: Int) {
        selectedIndex = idx
        recompute()
    }

    /// 面板几何基准回写(show/shiftPanel 时由控制器调用;固定透镜拖拽的平移以 panelOriginX 为基准)
    func applyPanelGeometry(originX: CGFloat) {
        panelOriginX = originX
    }

    /// 网格滚动状态归零(重建网格时调用):ScrollPosition 是持久宿主,带着旧偏移会在
    /// 生长中的窗口里弹簧回位,内容在框内滑动、和高度动画错步
    func resetGridScroll() {
        gridTopRow = 0
        gridScrollPosition = ScrollPosition()
    }

    func reset() {
        dragFraction = nil
        press = 0
        velocity = 0
        dragWindowStart = 0
        pinnedFrame = nil
        recompute()
    }

    func noteCellFrame(_ index: Int, _ frame: CGRect) {
        guard frames[index] != frame else { return } // 去重:onGeometryChange 重渲染时会重发相同值,
        frames[index] = frame                        // 不设防会形成 上报→@Published→重渲染→再上报 死循环
        recompute()
    }

    func noteRowFrame(_ frame: CGRect) {
        guard rowFrame != frame else { return }
        rowFrame = frame
    }

    // MARK: 交互

    func beginDrag(atX x: CGFloat, fallback: Int) {
        press = 1
        velocity = 0
        fixedLens = UserPrefs.dropletFixedLens // 门控快照:手势内恒定,设置改动下次拖拽生效
        dragFraction = fraction(at: x) ?? Double(fallback)
        let fs = windowIndices.compactMap { i in frames[i].map { "\(i):x\(Int($0.minX))w\(Int($0.width))" } }
        DebugLog.log("水滴 beginDrag x=\(String(format: "%.1f", x)) → frac=\(String(format: "%.2f", dragFraction ?? -1)) fallback=\(fallback) n=\(itemCount) 固定透镜=\(fixedLens) [\(fs.joined(separator: " "))]")
        if fixedLens {
            // 水滴钉在屏幕抓取点(D0 恒定),整条 bar 等着从它下面滑过去
            P0 = panelOriginX
            hop = 0
            dragWindowStart = 0
            avgPitch = max(24, rowFrame.width / CGFloat(max(1, min(8, itemCount))))
            grabFrames = frames
            if let cell = interpolatedFrame(at: dragFraction ?? 0) {
                let restH = min(barGlassHeight * 0.875, barGlassHeight - 2)
                let restW = cell.width + 12
                pinnedFrame = CGRect(x: cell.midX - restW / 2, y: cell.midY - restH / 2,
                                     width: restW, height: restH)
            }
            D0 = P0 + (pinnedFrame?.midX ?? x) // 水滴屏幕 x(此后恒定;仅相对量参与运算,基准误差抵消)
            updateBlob(P: P0)
            return
        }
        recompute()
    }

    /// 拖拽中: 直接把指针当前位置重映射为连续 fraction(beginDrag 同款 fraction(at:))。
    /// 【不能用增量累加】手势回调给的是相对起点的累计位移(location-startLocation),
    /// 若当增量逐事件加到 base 上,fraction 以事件数二次方暴涨——几百 ms 内钳到窗口末位,
    /// 表现即「按住还没出第一个词水滴就飞到最后一个候选」(kb10 实测日志钉死)。
    func drag(toX x: CGFloat) {
        guard let base = dragFraction else { return }
        let target = fraction(at: x) ?? base
        let hi = Double(max(0, min(7, itemCount - 1))) // 条恒显前 8 个,钳制在内
        let clamped = max(0.0, min(hi, target))
        let inst = (clamped - base) * 3.0
        velocity = velocity * 0.65 + max(-1, min(1, inst)) * 0.35
        DebugLog.log("水滴 drag toX=\(String(format: "%.1f", x)) base=\(String(format: "%.2f", base)) → \(String(format: "%.2f", clamped)) n=\(itemCount)")
        dragFraction = clamped
        recompute()
    }

    /// 固定透镜拖拽: 面板(玻璃条+字刚体)平移 P = P0 + dx + hop。
    /// hop = 窗口滑移补偿(精确词宽): 锚点词滑到窗口边缘时窗口平移一词宽,字在屏幕上冻结不跳。
    /// 水滴屏幕位置恒定 → 其条内位置随平移反向变化 → 不同候选从水滴下经过。
    /// dx 为手势累计位移(直接代入 P,绝不当增量二次累加——同 drag(toX:) 的 kb10 教训)。
    func drag(by dx: CGFloat) {
        guard dragFraction != nil else { return }
        let prev = dragFraction!
        var P = P0 + dx + hop
        var ws = dragWindowStart
        func anchorAt(_ P: CGFloat, _ ws: Int) -> Double {
            let drop = D0 - P // 水滴 candBar x(面板平移的负向)
            for i in ws..<min(ws + 8, itemCount) {
                if let fr = frames[i], drop >= fr.minX, drop < fr.maxX {
                    return Double(i) + min(1, max(0, (drop - fr.minX) / max(fr.width, 1)))
                }
            }
            return Double(ws) + (drop - 9) / max(avgPitch, 1) // 帧未回写/越端: 平均格宽回退
        }
        var a = anchorAt(P, ws)
        for _ in 0..<3 {
            if a > Double(ws + 6), ws + 8 < itemCount {
                hop += grabFrames[ws]?.width ?? avgPitch // 左缘词退出 → 面板回弹该词宽(字冻结)
                ws += 1
                P = P0 + dx + hop
                a = anchorAt(P, ws)
            } else if a < Double(ws + 1), ws > 0 {
                ws -= 1
                hop -= grabFrames[ws]?.width ?? avgPitch // 右缘进入 → 面板前进该词宽
                P = P0 + dx + hop
                a = anchorAt(P, ws)
            } else { break }
        }
        // 候选范围钳制: 水滴扫到首/尾候选即停
        if a < 0 { P += (0 - a) * avgPitch; a = 0 }
        if a > Double(itemCount - 1) { P -= (a - Double(itemCount - 1)) * avgPitch; a = Double(itemCount - 1) }
        let inst = (a - prev) * 3.0
        velocity = velocity * 0.65 + max(-1, min(1, inst)) * 0.35
        DebugLog.log("水滴固定透镜 drag dx=\(String(format: "%.1f", dx)) P=\(String(format: "%.1f", P)) ws=\(ws) hop=\(String(format: "%.1f", hop)) → frac=\(String(format: "%.2f", a))")
        dragFraction = a
        dragWindowStart = ws
        updateBlob(P: P)
        onPanelShift?(P)
    }

    func endDrag() {
        var f = dragFraction ?? Double(selectedIndex)
        if fixedLens {
            // 吸附: 水滴正下的词(当前渲染几何精确)
            f = dragFraction ?? Double(selectedIndex)
            if let pinned = pinnedFrame {
                for i in dragWindowStart..<min(dragWindowStart + 8, itemCount) {
                    if let fr = frames[i], pinned.midX >= fr.minX, pinned.midX < fr.maxX { f = Double(i); break }
                }
            }
        }
        press = 0
        velocity = 0
        dragFraction = nil
        dragWindowStart = 0
        pinnedFrame = nil
        recompute()
        onDrop?(f)
    }

    // MARK: 几何与渲染

    /// 条=恒显前 8 个;网格=全部(水滴按选中格定位,拖拽仅存在于条态)
    private var windowIndices: Range<Int> {
        gridMode ? 0..<max(0, itemCount) : 0..<min(8, max(0, itemCount))
    }

    private var currentCellFrame: CGRect? {
        dragFraction.flatMap { interpolatedFrame(at: $0) }
    }

    /// 水滴锚定下标(拖拽中随手指,平时 = 选中项)
    private var activeIndex: Int {
        dragFraction.map { max(0, min(itemCount - 1, Int($0.rounded()))) } ?? selectedIndex
    }

    /// 连续下标 → cell frame 插值(候选宽度不一,按实际 frame 线性插)
    private func interpolatedFrame(at f: Double) -> CGRect? {
        let keys = windowIndices.filter { frames[$0] != nil }
            .sorted { frames[$0]!.minX < frames[$1]!.minX }
        guard let firstKey = keys.first, let firstFrame = frames[firstKey] else { return nil }
        func frame(_ i: Int) -> CGRect? {
            guard let fr = frames[i], fr.width > 0, fr.height > 0 else { return nil }
            return fr
        }
        if f <= Double(firstKey) { return firstFrame }
        if let lastKey = keys.last, let lastFrame = frame(lastKey), f >= Double(lastKey) { return lastFrame }
        let i0 = Int(floor(f))
        guard let a = frame(i0), let b = frame(i0 + 1) else { return firstFrame }
        let t = f - Double(i0)
        let x = a.minX + (b.minX - a.minX) * t
        let w = a.width + (b.width - a.width) * t
        return CGRect(x: x, y: a.minY, width: w, height: max(a.height, b.height))
    }

    /// 候选条 x 坐标 → 连续全局下标(按 cell 中心分段线性)
    private func fraction(at x: CGFloat) -> Double? {
        let keys = windowIndices.filter { frames[$0] != nil }
            .sorted { frames[$0]!.minX < frames[$1]!.minX }
        guard let first = keys.first, let last = keys.last else { return nil }
        if x <= frames[first]!.midX { return Double(first) }
        if x >= frames[last]!.midX { return Double(last) }
        for k in 0..<(keys.count - 1) {
            let a = keys[k], b = keys[k + 1]
            let ca = frames[a]!.midX, cb = frames[b]!.midX
            if x >= ca, x <= cb, cb > ca {
                return Double(a) + Double((x - ca) / (cb - ca))
            }
        }
        return Double(first)
    }

    /// 固定透镜拖拽: 水滴 blob(candBar 坐标)= 屏幕恒定点 D0 在面板坐标系中的投影,仅按压缩放 + 速度挤压
    private func updateBlob(P: CGFloat) {
        guard let pinned = pinnedFrame else { return }
        let rest = CGRect(x: D0 - P - pinned.width / 2, y: pinned.minY,
                          width: pinned.width, height: pinned.height)
        let pressScale = 1 + 0.35 * press
        let vv = max(-1, min(1, velocity))
        let sx = pressScale / (1 - max(-0.2, min(0.2, vv * 0.075)))
        let sy = pressScale * (1 - max(-0.2, min(0.2, vv * 0.025)))
        blobFrame = rest.scaledAboutCenter(sx: sx, sy: sy)
    }

    /// 重算水滴几何(折射由 overlay 的 layerEffect 直接在幽灵层上做,模型只管几何)
    func recompute() {
        if fixedLensDragging { return } // 固定透镜拖拽中: 水滴几何由 drag(by:)/updateBlob 维护
        // 网格态直取选中格 frame!interpolatedFrame 的 minX 排序是条态单行逻辑(单行里 minX 序=下标序),
        // 二维网格下 keys.last 是「末列格」(99 候选时=下标 95,倒数第二行最后一列),
        // f ≥ lastKey 的选中会全部错位吸到末列格——即「到不了最后一行/锁死在倒数第二行最后一列/水滴叠在别的候选上」
        let target: CGRect? = gridMode ? frames[selectedIndex]
                                       : interpolatedFrame(at: dragFraction ?? Double(selectedIndex))
        guard !suppressed, var cell = target else {
            if blobFrame != nil {
                DebugLog.log("水滴几何 → 隐藏 suppressed=\(suppressed) frac=\(dragFraction.map { String(format: "%.2f", $0) } ?? "nil")")
            }
            blobFrame = nil
            cellFrame = nil
            return
        }
        // 网格态: 滚动跟随存在帧间竞态(选中格新 frame 尚未随滚动重报,旧值可能在视口外),
        // 把水滴钳回滚动视口,瞬态也不出候选框;
        // 若在跟随有效期内仍出视口 = 滚动指令被视图更新竞态吞掉 → 立即补发(自愈闭环)
        if gridMode, let vp = gridViewport, vp.width > 0, cell.height > 0 {
            let clampedY = min(max(cell.origin.y, vp.minY), vp.maxY - cell.height)
            if clampedY != cell.origin.y {
                if Date() < gridFollowUntil {
                    let y = CGFloat(gridTopRow) * gridRowPitch
                    DebugLog.log("水滴钳回+补发滚动 y=\(Int(y)) (原 \(String(format: "%.1f", cell.origin.y)))")
                    gridScrollPosition.scrollTo(point: CGPoint(x: 0, y: y))
                }
                cell.origin.y = clampedY
            }
        }
        // 静止尺寸: 条=高 ≈0.875×玻璃条(Kyant0 水滴 56/条 64),宽 = cell + 6;
        // 网格=格四周再放一圈(字不贴框)
        let restH = gridMode ? min(cell.height + 8, barGlassHeight - 2)
                             : min(barGlassHeight * 0.875, barGlassHeight - 2)
        let restW = cell.width + 12
        let rest = CGRect(x: cell.midX - restW / 2, y: cell.midY - restH / 2, width: restW, height: restH)
        // 按压放大 1.35×(Kyant0 pressedScale 78/56)+ 速度挤压拉伸(layerBlock 同款公式)
        let pressScale = 1 + 0.35 * press
        let v = max(-1, min(1, velocity))
        let sx = pressScale / (1 - max(-0.2, min(0.2, v * 0.075)))
        let sy = pressScale * (1 - max(-0.2, min(0.2, v * 0.025)))
        blobFrame = rest.scaledAboutCenter(sx: sx, sy: sy)
        cellFrame = cell
        if dragFraction != nil || press > 0 { // 交互期几何(静止布局期 8 个 cell 回写会刷屏,不记)
            DebugLog.log("水滴几何 frac=\(String(format: "%.2f", dragFraction ?? Double(selectedIndex))) sel=\(selectedIndex) cell=\(NSStringFromRect(cell)) blob=\(NSStringFromRect(blobFrame!))")
        }
    }
}

private extension CGRect {
    func scaledAboutCenter(sx: CGFloat, sy: CGFloat) -> CGRect {
        CGRect(x: midX - width * sx / 2, y: midY - height * sy / 2, width: width * sx, height: height * sy)
    }
}

/// 浮动选中胶囊状态模型(独立于 CandidateBarView / CandidateGridView 观察,避免几何回写触发布局循环)。
final class CandidateSelectionModel: ObservableObject {
    static let shared = CandidateSelectionModel()
    /// 常规打字/方向键切换用的利落弹簧(无拖拽感尾音);展开/收起过渡由 reveal 1:1 驱动,不走此弹簧
    static let pillAnimation = Animation.spring(response: 0.14, dampingFraction: 0.95)

    @Published private(set) var barRect: CGRect? = nil
    @Published private(set) var animateBar: Bool = false
    /// 正常打字/删改/收起落位/静态渲染时用内联胶囊(零动画、零滞后);
    /// 仅在同候选列表内用 ←/→ 切换时隐藏内联胶囊、启用浮动胶囊滑动
    @Published private(set) var showsInlineBarPill: Bool = true
    @Published private(set) var gridRect: CGRect? = nil
    @Published private(set) var animateGrid: Bool = false

    private var barFrames: [Int: CGRect] = [:]
    private var lastBarTexts: [String] = []
    private var barSelectedIndex: Int = -1
    private var barHasValidSelection: Bool = false
    private var disclosureBarRect: CGRect? = nil
    private var disclosureGridRect: CGRect? = nil
    private var isDisclosureDriven: Bool = false
    private var lastKnownGridRect: CGRect? = nil

    var currentBarFrames: [Int: CGRect] { barFrames }
    var currentBarTexts: [String] { lastBarTexts }

    static func lerp(_ a: CGRect, _ b: CGRect, t: CGFloat) -> CGRect {
        let p = min(1, max(0, t))
        return CGRect(
            x: a.origin.x + (b.origin.x - a.origin.x) * p,
            y: a.origin.y + (b.origin.y - a.origin.y) * p,
            width: a.size.width + (b.size.width - a.size.width) * p,
            height: a.size.height + (b.size.height - a.size.height) * p
        )
    }

    func reset() {
        barFrames = [:]
        lastBarTexts = []
        barSelectedIndex = -1
        barHasValidSelection = false
        disclosureBarRect = nil
        disclosureGridRect = nil
        isDisclosureDriven = false
        lastKnownGridRect = nil
        animateBar = false
        barRect = nil
        showsInlineBarPill = true
        animateGrid = false
        gridRect = nil
    }

    func syncBar(selectedIndex: Int, validTexts: [String], isPlaceholder: Bool, panelVisible: Bool) {
        let validCount = validTexts.count
        barFrames = barFrames.filter { $0.key >= 0 && $0.key < validCount }
        let textsChanged = validTexts != lastBarTexts
        let selectionChanged = selectedIndex != barSelectedIndex
        lastBarTexts = validTexts
        barSelectedIndex = selectedIndex
        barHasValidSelection = !isPlaceholder && selectedIndex >= 0 && selectedIndex < validCount
        guard barHasValidSelection else {
            showsInlineBarPill = true
            animateBar = false
            barRect = nil
            return
        }
        guard !isDisclosureDriven else { return }
        if textsChanged || !panelVisible {
            // 正常打字/删改/候选刷新/首次显示:内联胶囊直接贴字瞬变,无长度伸缩动画
            showsInlineBarPill = true
            animateBar = false
            if let cached = barFrames[selectedIndex], cached.width > 0, cached.height > 0 {
                barRect = cached
            }
        } else if selectionChanged {
            // 同一组候选内 ←/→ 切换选中项:浮动胶囊顺滑游动
            if let cached = barFrames[selectedIndex], cached.width > 0, cached.height > 0,
               barRect != nil {
                showsInlineBarPill = false
                applyBarRect(cached, animated: true)
            } else {
                showsInlineBarPill = true
                animateBar = false
            }
        }
    }

    func noteBarFrame(_ index: Int, _ frame: CGRect) {
        guard frame.width > 0, frame.height > 0, barFrames[index] != frame else { return }
        barFrames[index] = frame
        guard barHasValidSelection, index == barSelectedIndex, !isDisclosureDriven else { return }
        if showsInlineBarPill {
            // 静默同步隐藏的浮动胶囊几何,确保下次 ←/→ 或 ↓ 展开时起点精确
            animateBar = false
            barRect = frame
        } else {
            applyBarRect(frame, animated: true)
        }
    }

    func beginExpandMorph(targetGridRect: CGRect?, reveal: CGFloat) {
        if isDisclosureDriven, disclosureBarRect != nil {
            if let targetGridRect, targetGridRect.width > 0, targetGridRect.height > 0 {
                disclosureGridRect = targetGridRect
                lastKnownGridRect = targetGridRect
            }
            updateDisclosure(reveal: reveal)
            return
        }
        let sourceBar = barFrames[barSelectedIndex] ?? barRect
        if let fromBar = sourceBar, fromBar.width > 0, fromBar.height > 0,
           let toGrid = targetGridRect, toGrid.width > 0, toGrid.height > 0 {
            disclosureBarRect = CGRect(x: fromBar.minX, y: 1, width: fromBar.width, height: fromBar.height)
            disclosureGridRect = toGrid
            lastKnownGridRect = toGrid
            isDisclosureDriven = true
            updateDisclosure(reveal: reveal)
        } else {
            isDisclosureDriven = false
            disclosureBarRect = nil
            disclosureGridRect = nil
            animateGrid = false
            gridRect = targetGridRect
            lastKnownGridRect = targetGridRect
        }
    }

    func beginCollapseMorph(gridTopRow: Int, targetBarIndex: Int, reveal: CGFloat) {
        if isDisclosureDriven, disclosureBarRect != nil, disclosureGridRect != nil {
            if let exactBar = barFrames[targetBarIndex], exactBar.width > 0, exactBar.height > 0 {
                disclosureBarRect = CGRect(x: exactBar.minX, y: 1, width: exactBar.width, height: exactBar.height)
            }
            updateDisclosure(reveal: reveal)
            return
        }
        if gridTopRow == 0,
           let fromGrid = lastKnownGridRect ?? gridRect,
           fromGrid.minY < 30, fromGrid.width > 0, fromGrid.height > 0,
           let toBar = barFrames[targetBarIndex] ?? (targetBarIndex == barSelectedIndex ? barRect : nil),
           toBar.width > 0, toBar.height > 0 {
            disclosureBarRect = CGRect(x: toBar.minX, y: 1, width: toBar.width, height: toBar.height)
            disclosureGridRect = fromGrid
            isDisclosureDriven = true
            updateDisclosure(reveal: reveal)
        } else {
            isDisclosureDriven = false
            disclosureBarRect = nil
            disclosureGridRect = nil
        }
    }

    func beginCollapseMorph(fromGridRect: CGRect?, toBarRect: CGRect?, reveal: CGFloat) {
        if let fromGrid = fromGridRect,
           fromGrid.minY < 30, fromGrid.width > 0, fromGrid.height > 0,
           let toBar = toBarRect,
           toBar.width > 0, toBar.height > 0 {
            disclosureBarRect = CGRect(x: toBar.minX, y: 1, width: toBar.width, height: toBar.height)
            disclosureGridRect = fromGrid
            lastKnownGridRect = fromGrid
            isDisclosureDriven = true
            updateDisclosure(reveal: reveal)
        } else {
            cancelDisclosureMorph()
        }
    }

    func updateDisclosure(reveal: CGFloat) {
        guard isDisclosureDriven, let fromBar = disclosureBarRect, let toGrid = disclosureGridRect else { return }
        let interpolated = Self.lerp(fromBar, toGrid, t: reveal)
        guard gridRect != interpolated || animateGrid else { return }
        animateGrid = false
        gridRect = interpolated
    }

    func finishExpandDisclosure() {
        guard isDisclosureDriven else { return }
        let finalRect = disclosureGridRect ?? lastKnownGridRect ?? gridRect
        isDisclosureDriven = false
        disclosureBarRect = nil
        disclosureGridRect = nil
        animateGrid = false
        if let finalRect { gridRect = finalRect }
    }

    func finishCollapseToBar(barSelectedIndex: Int, validTexts: [String], isPlaceholder: Bool) {
        if validTexts != lastBarTexts {
            barFrames = [:]
        }
        let landedRect = barFrames[barSelectedIndex]
            ?? (isDisclosureDriven ? disclosureBarRect : nil)
            ?? (validTexts == lastBarTexts ? barRect : nil)
        isDisclosureDriven = false
        disclosureBarRect = nil
        disclosureGridRect = nil
        lastBarTexts = validTexts
        self.barSelectedIndex = barSelectedIndex
        barHasValidSelection = !isPlaceholder && barSelectedIndex >= 0 && barSelectedIndex < validTexts.count
        showsInlineBarPill = true
        animateBar = false
        barRect = (barHasValidSelection && landedRect != nil && landedRect!.width > 0 && landedRect!.height > 0)
            ? landedRect : nil
    }

    /// 取消进行中的 条↔网格 胶囊过渡(收起中的网格被整体换掉时,旧起点已无意义)
    func cancelDisclosureMorph() {
        isDisclosureDriven = false
        disclosureBarRect = nil
        disclosureGridRect = nil
    }

    func syncGridRect(_ rect: CGRect?) {
        lastKnownGridRect = rect
        if isDisclosureDriven {
            if let rect, rect.width > 0, rect.height > 0 {
                disclosureGridRect = rect
            }
            return
        }
        guard let target = rect, target.width > 0, target.height > 0 else {
            animateGrid = false
            gridRect = nil
            return
        }
        applyGridRect(target, animated: gridRect != nil)
    }

    private func applyBarRect(_ rect: CGRect, animated: Bool) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard barRect != rect else { return }
        animateBar = shouldAnimate
        barRect = rect
    }

    private func applyGridRect(_ rect: CGRect, animated: Bool) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard gridRect != rect else { return }
        animateGrid = shouldAnimate
        gridRect = rect
    }
}

/// 展开/收起过渡期间的首行横移与条尾附件(| ▾ / 溢出词)动画模型。
/// 独立于 CandidateGridView 观察,仅在 reveal 推进帧发布变更;正常打字、方向键与静止布局零开销。
final class CandidateDisclosureMorphModel: ObservableObject {
    static let shared = CandidateDisclosureMorphModel()

    struct OverflowBarItem: Identifiable, Equatable {
        var id: Int { item.index }
        let item: CandidateItem
        let barX: CGFloat
        let numberWidth: CGFloat
    }

    @Published private(set) var isActive: Bool = false
    @Published private(set) var reveal: CGFloat = 0
    @Published private(set) var overflowBarItems: [OverflowBarItem] = []
    @Published private(set) var showsTrailingChrome: Bool = false

    private struct Row0Key: Equatable {
        let index: Int
        let text: String
    }

    private(set) var row0StartDeltaX: [Int: CGFloat] = [:]
    private(set) var extraGridIndices: Set<Int> = []
    private var overflowShift: CGFloat = 0
    private var activeGridRow0Signature: [Row0Key] = []
    private var storedBarItems: [CandidateItem] = []
    private var storedBarSelectedIndex: Int = 0
    private var storedBarFrames: [Int: CGRect] = [:]
    private var storedBarTexts: [String] = []
    private var storedItemLimit: Int = CandidateBarMetrics.maxItems

    static func estimatedBarFrames(items: [CandidateItem], selectedIndex: Int,
                                   fontSize: Int, panelWidth: CGFloat,
                                   itemLimit: Int = CandidateBarMetrics.maxItems) -> [Int: CGRect] {
        let count = CandidateBarMetrics.fittingCount(
            items, width: panelWidth, fontSize: fontSize,
            itemLimit: itemLimit, cellPadding: 5)
        let window = Array(items.prefix(count))
        let numberWidth: CGFloat = window.count > 9 ? 11 : 8
        let cellPadding: CGFloat = 5
        let height: CGFloat = (CGFloat(fontSize) * 1.215 + 8).rounded()
        let regularFont = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .regular)
        let boldFont = NSFont.systemFont(ofSize: CGFloat(fontSize), weight: .semibold)
        var frames: [Int: CGRect] = [:]
        var x: CGFloat = 0
        for item in window {
            let font = item.index == selectedIndex ? boldFont : regularFont
            let textWidth = (item.text as NSString).size(withAttributes: [.font: font]).width
            let width = textWidth + numberWidth + 2 + cellPadding * 2
            frames[item.index] = CGRect(x: x, y: 1, width: width, height: height)
            x += width + 1
        }
        return frames
    }

    static func gridRow0XPositions(row0: [CandidateItem], fontSize: Int, contentWidth: CGFloat,
                                   grouped: Bool, minimumCellWidth: CGFloat?,
                                   numberSlotWidth: CGFloat,
                                   barFirstRowCount: Int = 0) -> [Int: CGFloat] {
        var x: CGFloat = grouped ? 54 : 1
        var positions: [Int: CGFloat] = [:]
        let barLayout = barFirstRowCount > 0 && !grouped
        for item in row0 {
            positions[item.index] = x
            let width = CandidateFlowLayout.gridCellWidth(
                for: item.text, fontSize: fontSize, contentWidth: contentWidth,
                grouped: grouped, minimumCellWidth: minimumCellWidth,
                numberSlotWidth: numberSlotWidth, barLayout: barLayout)
            x += width + 1
        }
        return positions
    }

    static func cellOffsetX(startDelta: CGFloat, reveal: CGFloat) -> CGFloat {
        let p = min(1, max(0, reveal))
        return startDelta * (1 - p)
    }

    static func extraGridCellOpacity(reveal: CGFloat) -> Double {
        let p = min(1, max(0, Double(reveal)))
        return min(1, max(0, (p - 0.12) / 0.38))
    }

    static func trailingChromeOpacity(reveal: CGFloat) -> Double {
        let p = min(1, max(0, Double(reveal)))
        return max(0, 1 - p / 0.30)
    }

    static func overflowItemOffsetX(shift: CGFloat, reveal: CGFloat) -> CGFloat {
        let p = min(1, max(0, reveal))
        return shift * min(1, p / 0.30)
    }

    func cellOffsetX(for index: Int) -> CGFloat {
        guard isActive else { return 0 }
        return Self.cellOffsetX(startDelta: row0StartDeltaX[index] ?? 0, reveal: reveal)
    }

    func cellOpacity(for index: Int) -> Double {
        guard isActive, extraGridIndices.contains(index) else { return 1 }
        return Self.extraGridCellOpacity(reveal: reveal)
    }

    var trailingChromeOpacity: Double {
        guard isActive, showsTrailingChrome else { return 0 }
        return Self.trailingChromeOpacity(reveal: reveal)
    }

    var overflowOffsetX: CGFloat {
        guard isActive else { return 0 }
        return Self.overflowItemOffsetX(shift: overflowShift, reveal: reveal)
    }

    func begin(barItems: [CandidateItem], barSelectedIndex: Int,
               barFrames: [Int: CGRect], barTexts: [String],
               gridRow0: [CandidateItem], fontSize: Int, panelWidth: CGFloat,
               itemLimit: Int, grouped: Bool, symbolGrid: Bool, nameGrid: Bool,
               barFirstRowCount: Int, minimumCellWidth: CGFloat?,
               numberSlotWidth: CGFloat, gridTopRow: Int, reveal: CGFloat) {
        let row0Sig = gridRow0.map { Row0Key(index: $0.index, text: $0.text) }
        if isActive, gridTopRow == 0, !grouped, !symbolGrid, !nameGrid, barFirstRowCount == 0,
           row0Sig == activeGridRow0Signature {
            update(reveal: reveal)
            return
        }
        let visibleCount = CandidateBarMetrics.fittingCount(
            barItems, width: panelWidth, fontSize: fontSize,
            itemLimit: itemLimit, cellPadding: 5)
        let visibleBar = Array(barItems.prefix(visibleCount))
        storedBarItems = visibleBar
        storedBarSelectedIndex = barSelectedIndex
        storedBarFrames = barFrames
        storedBarTexts = barTexts
        storedItemLimit = itemLimit

        let canMorphRow0 = !grouped && !symbolGrid && !nameGrid && barFirstRowCount == 0
            && gridTopRow == 0 && !visibleBar.isEmpty && !gridRow0.isEmpty
        guard canMorphRow0 else {
            clearMorphState()
            return
        }

        var barFrameMap = Self.estimatedBarFrames(
            items: visibleBar, selectedIndex: barSelectedIndex,
            fontSize: fontSize, panelWidth: panelWidth, itemLimit: itemLimit)
        if barTexts == visibleBar.map(\.text) {
            for (idx, frame) in barFrames where frame.width > 0 && barFrameMap[idx] != nil {
                barFrameMap[idx] = frame
            }
        }
        let contentWidth = panelWidth - 2 * CandidatePanelLayout.insetH
        let gridXMap = Self.gridRow0XPositions(
            row0: gridRow0, fontSize: fontSize, contentWidth: contentWidth,
            grouped: grouped, minimumCellWidth: minimumCellWidth,
            numberSlotWidth: numberSlotWidth, barFirstRowCount: barFirstRowCount)
        let lastBarMaxX = visibleBar.last.flatMap { barFrameMap[$0.index]?.maxX } ?? 0

        var deltas: [Int: CGFloat] = [:]
        var extras: Set<Int> = []
        var matchedIndices: Set<Int> = []
        var lastMatchedIndex: Int? = nil

        for item in gridRow0 {
            guard let gridX = gridXMap[item.index] else { continue }
            if item.index >= 0, item.index < visibleBar.count,
               visibleBar[item.index].text == item.text,
               let barFrame = barFrameMap[item.index] {
                deltas[item.index] = barFrame.minX - gridX
                matchedIndices.insert(item.index)
                lastMatchedIndex = item.index
            } else if item.index >= visibleBar.count {
                extras.insert(item.index)
                deltas[item.index] = lastBarMaxX - gridX
            }
        }

        guard !matchedIndices.isEmpty else {
            clearMorphState()
            return
        }

        let numberWidth: CGFloat = visibleBar.count > 9 ? 11 : 8
        let overflows = visibleBar.compactMap { barItem -> OverflowBarItem? in
            guard !matchedIndices.contains(barItem.index), barItem.index >= gridRow0.count,
                  let frame = barFrameMap[barItem.index] else { return nil }
            return OverflowBarItem(item: barItem, barX: frame.minX, numberWidth: numberWidth)
        }

        overflowShift = min(18, max(0, -(lastMatchedIndex.flatMap { deltas[$0] } ?? 0)))
        row0StartDeltaX = deltas
        extraGridIndices = extras
        overflowBarItems = overflows
        showsTrailingChrome = true
        activeGridRow0Signature = row0Sig
        self.reveal = reveal
        isActive = true
    }

    func refreshForMidFlightUpdate(barItems: [CandidateItem]? = nil,
                                   barSelectedIndex: Int? = nil,
                                   barFrames: [Int: CGRect]? = nil,
                                   barTexts: [String]? = nil,
                                   gridRow0: [CandidateItem], fontSize: Int, panelWidth: CGFloat,
                                   itemLimit: Int? = nil, grouped: Bool, symbolGrid: Bool, nameGrid: Bool,
                                   barFirstRowCount: Int, minimumCellWidth: CGFloat?,
                                   numberSlotWidth: CGFloat, gridTopRow: Int, reveal: CGFloat) {
        let wasActive = isActive
        let effectiveBarItems = barItems ?? storedBarItems
        let effectiveBarSelected = barSelectedIndex ?? storedBarSelectedIndex
        let effectiveBarFrames = barFrames ?? storedBarFrames
        let effectiveBarTexts = barTexts ?? storedBarTexts
        let effectiveLimit = itemLimit ?? storedItemLimit
        guard wasActive else { return }
        isActive = false
        activeGridRow0Signature = []
        begin(barItems: effectiveBarItems, barSelectedIndex: effectiveBarSelected,
              barFrames: effectiveBarFrames, barTexts: effectiveBarTexts,
              gridRow0: gridRow0, fontSize: fontSize, panelWidth: panelWidth,
              itemLimit: effectiveLimit, grouped: grouped, symbolGrid: symbolGrid, nameGrid: nameGrid,
              barFirstRowCount: barFirstRowCount, minimumCellWidth: minimumCellWidth,
              numberSlotWidth: numberSlotWidth, gridTopRow: gridTopRow, reveal: reveal)
    }

    func update(reveal: CGFloat) {
        guard isActive, self.reveal != reveal else { return }
        self.reveal = reveal
    }

    func finish() {
        isActive = false
        reveal = 1
        overflowBarItems = []
        showsTrailingChrome = false
        row0StartDeltaX = [:]
        extraGridIndices = []
        activeGridRow0Signature = []
        overflowShift = 0
    }

    func reset() {
        clearMorphState()
        reveal = 0
        storedBarItems = []
        storedBarSelectedIndex = 0
        storedBarFrames = [:]
        storedBarTexts = []
        storedItemLimit = CandidateBarMetrics.maxItems
    }

    private func clearMorphState() {
        isActive = false
        overflowBarItems = []
        showsTrailingChrome = false
        row0StartDeltaX = [:]
        extraGridIndices = []
        activeGridRow0Signature = []
        overflowShift = 0
    }
}

private struct DisclosureRowCellMorph: ViewModifier {
    let index: Int
    @ObservedObject var morph: CandidateDisclosureMorphModel

    func body(content: Content) -> some View {
        content
            .offset(x: morph.cellOffsetX(for: index))
            .opacity(morph.cellOpacity(for: index))
    }
}

private struct DisclosureBarChromeOverlay: View {
    @ObservedObject var morph: CandidateDisclosureMorphModel
    let barHeight: CGFloat
    let fontSize: Int
    let accentColor: Color
    let accentDarkText: Bool

    var body: some View {
        let chromeAlpha = morph.trailingChromeOpacity
        if chromeAlpha > 0.001 {
            ZStack(alignment: .topLeading) {
                ForEach(morph.overflowBarItems) { overflow in
                    CandidateCell(item: overflow.item,
                                  number: "\(overflow.item.index + 1)",
                                  active: false,
                                  gridCell: false,
                                  showsNumber: true,
                                  numberWidth: overflow.numberWidth,
                                  horizontalPadding: 5,
                                  accentColor: accentColor,
                                  accentDarkText: accentDarkText,
                                  fontSize: fontSize)
                        .offset(x: overflow.barX + morph.overflowOffsetX)
                }
                HStack(spacing: 1) {
                    Spacer(minLength: 0)
                    Rectangle()
                        .fill(Color.primary.opacity(0.14))
                        .frame(width: 1, height: 12)
                        .padding(.horizontal, 3)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .frame(width: 20, height: barHeight)
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: barHeight, alignment: .leading)
            .opacity(chromeAlpha)
            .allowsHitTesting(false)
        }
    }
}

private struct BarSelectionPillView: View {
    @ObservedObject var selection: CandidateSelectionModel
    let color: Color

    var body: some View {
        Color.clear
            .overlay(alignment: .topLeading) {
                if let rect = selection.barRect {
                    Capsule()
                        .fill(color)
                        .frame(width: max(1, rect.width), height: max(1, rect.height))
                        .position(x: rect.midX, y: rect.midY)
                        .animation(selection.animateBar ? CandidateSelectionModel.pillAnimation : nil,
                                   value: rect)
                        .opacity(selection.showsInlineBarPill ? 0 : 1)
                        .animation(nil, value: selection.showsInlineBarPill)
                }
            }
            .allowsHitTesting(false)
    }
}

private struct GridSelectionPillView: View {
    @ObservedObject var selection: CandidateSelectionModel
    let fallbackRect: CGRect?
    let color: Color

    var body: some View {
        let activeRect = selection.gridRect ?? fallbackRect
        Color.clear
            .overlay(alignment: .topLeading) {
                if let rect = activeRect {
                    Capsule()
                        .fill(color)
                        .frame(width: max(1, rect.width), height: max(1, rect.height))
                        .position(x: rect.midX, y: rect.midY)
                        .animation(selection.animateGrid ? CandidateSelectionModel.pillAnimation : nil,
                                   value: rect)
                }
            }
            .allowsHitTesting(false)
    }
}

private struct FallbackBarPillView: View {
    @ObservedObject var selection: CandidateSelectionModel
    let color: Color

    var body: some View {
        if selection.showsInlineBarPill {
            Capsule().fill(color)
        }
    }
}

struct CandidateBarView: View {
    var barItems: [CandidateItem]   // 顶部候选条：当前页
    var barSelectedIndex: Int
    var gridItems: [CandidateItem]  // 展开网格：非当前页候选
    var gridSelectedIndex: Int
    var barItemLimit: Int = CandidateBarMetrics.maxItems
    var expanded: Bool              // ↓ 展开的滚动网格态
    var layout = CandidatePanelLayout()
    @ObservedObject var droplet: CandidateDropletModel
    var selection: CandidateSelectionModel = .shared
    var disclosureMorph: CandidateDisclosureMorphModel = .shared
    @ObservedObject private var accentStore = AccentStore.shared
    var selectedCategory: GridCategory = .frequency
    var gridGrouped: Bool = false
    var symbolGrid = false
    var nameGrid = false
    var barFirstRowCount = 0        // 词频网格首行(候选条那一行)的格数,0 = 无此行
    var onSelectCategory: (GridCategory) -> Void = { _ in }
    var onSelectBar: (Int) -> Void
    var onSelectGrid: (Int) -> Void
    var onToggleExpand: () -> Void  // ▾/▴ 展开收起网格

    var body: some View {
        let width = layout.width - 2 * CandidatePanelLayout.insetH
        // 条行与网格段二选一:展开态由窗口高度生长(reveal 裁剪)露出网格,不换第二套内容。
        // 内容切换禁止挂隐式动画(曾与窗口生长叠加成"淡入淡出+长度替换")
        VStack(alignment: .leading, spacing: 0) {
            if expanded {
                expandedSection
                    .frame(width: width, height: layout.expandedContentHeight)
            } else {
                barRow
                    .frame(width: width, height: layout.barHeight, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.horizontal, CandidatePanelLayout.insetH)
        .padding(.vertical, CandidatePanelLayout.insetV)
        .coordinateSpace(name: "candBar")
        .environment(\.locale, Locale(identifier: "zh-Hans"))
    }

    private var expandedSection: some View {
        VStack(spacing: 0) {
            CandidateGridView(items: gridItems, selectedIndex: gridSelectedIndex, droplet: droplet,
                              selection: selection,
                              disclosureMorph: disclosureMorph,
                              fontSize: layout.fontSize,
                              contentWidth: layout.width - 2 * CandidatePanelLayout.insetH,
                              maxPerRow: symbolGrid ? 10 : 6,
                              minimumCellWidth: symbolGrid ? 28 : nil,
                              numberSlotWidth: symbolGrid ? 12 : 8,
                              labelWidth: symbolGrid ? 12 : 8,
                              accentColor: accentStore.color,
                              accentDarkText: accentStore.usesDarkText,
                              grouped: gridGrouped, expanded: expanded,
                              // 词频网格首行 = 候选条那一行(词不换位);分组/符号/人名/其他分类传 0,照常等宽列
                              barFirstRowCount: barFirstRowCount,
                              onSelect: onSelectGrid, onCollapse: onToggleExpand)
                .frame(height: CandidatePanelLayout.gridHeight)
                .overlay(alignment: .topLeading) {
                    DisclosureBarChromeOverlay(morph: disclosureMorph,
                                               barHeight: layout.barHeight,
                                               fontSize: layout.fontSize,
                                               accentColor: accentStore.color,
                                               accentDarkText: accentStore.usesDarkText)
                }
            Rectangle()
                .fill(Color.primary.opacity(0.06))
                .frame(height: CandidatePanelLayout.dividerHeight)
                .padding(.top, layout.sectionSpacing)
            Group {
                if symbolGrid {
                    HStack {
                        Spacer()
                        Text("数学符号 · 点击直接上屏 · ↑ 收起")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else if nameGrid {
                    HStack {
                        Spacer()
                        Text("人名 · 数字/方向键选择 · ↑ 收起")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                } else {
                    GridCategoryStrip(selection: selectedCategory, onSelect: onSelectCategory)
                }
            }
            .frame(height: layout.footerHeight)
        }
    }

    // MARK: 顶部候选条：收起/展开都是同一行，展开时下方再长出网格

    private var barRow: some View {
        let window = Array(barItems.prefix(
            CandidateBarMetrics.fittingCount(
                barItems, width: layout.width, fontSize: layout.fontSize,
                itemLimit: barItemLimit, cellPadding: 5)))
        let availableWidth = CandidateBarMetrics.availableWidth(for: layout.width)
        let numberWidth: CGFloat = window.count > 9 ? 11 : 8
        let cellPadding: CGFloat = 5
        return HStack(spacing: 1) {
            HStack(spacing: 1) {
                ForEach(window) { item in
                    CandidateCell(item: item,
                                  number: "\(item.index + 1)",
                                  active: item.index == barSelectedIndex,
                                  gridCell: false,
                                  showsNumber: true,
                                  numberWidth: numberWidth,
                                  horizontalPadding: cellPadding,
                                  accentColor: accentStore.color,
                                  accentDarkText: accentStore.usesDarkText,
                                  fontSize: layout.fontSize,
                                  selection: selection)
                        .layoutPriority(item.index == barSelectedIndex ? 1 : 0)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("barRow")) } action: { _, new in
                            selection.noteBarFrame(item.index, new)
                        }
                        .onTapGesture { onSelectBar(item.index) }
                }
            }
            .frame(maxWidth: availableWidth, alignment: .leading)
            .coordinateSpace(name: "barRow")
            .background(alignment: .topLeading) {
                BarSelectionPillView(selection: selection, color: accentStore.color)
            }
            .clipped()
            Spacer(minLength: 0)
            Rectangle()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 1, height: 12)
                .padding(.horizontal, 3)
            expandChevron(expanded ? "▴" : "▾")
                .frame(width: 20, height: layout.barHeight)
                .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    /// 按住即抓起水滴(跳到按压处的候选),左右拖连续跟手;
    /// 松手吸附候选并上屏(轻点 = 位移 0 的拖拽,与点选一致)。
    /// 坐标空间 = candBar(frames 全在此空间);固定透镜开时走 drag(by:)(面板平移),否则 drag(toX:)(水滴滑动)。
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("candBar"))
            .onChanged { v in
                if droplet.dragFraction == nil {
                    droplet.beginDrag(atX: v.startLocation.x, fallback: 0)
                } else if droplet.fixedLensDragging {
                    droplet.drag(by: v.location.x - v.startLocation.x)
                } else {
                    droplet.drag(toX: v.location.x)
                }
            }
            .onEnded { _ in droplet.endDrag() }
    }

    /// 幽灵行快照内容(强调色样式,与正常行逐像素同布局;ImageRenderer 离屏渲染用)。
    /// windowStart: 固定透镜拖拽中的局部窗口起点(须与 barView 同窗,折射内容才逐像素对得上)
    static func ghostSnapshotRow(items: [CandidateItem], windowStart: Int = 0) -> some View {
        let end = min(windowStart + 8, items.count)
        return HStack(spacing: 3) {
            ForEach(windowStart < end ? Array(items[windowStart..<end]) : []) { item in
                CandidateCell(item: item,
                              number: "\(item.index - windowStart + 1)",
                              active: true, ghost: true)
            }
        }
    }

    private func expandChevron(_ symbol: String) -> some View {
        Image(systemName: symbol == "▾" ? "chevron.down" : "chevron.up")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .contentShape(Rectangle())
            .onTapGesture { onToggleExpand() }
    }
}

/// cell frame 回写(onGeometryChange 需 macOS 15+,低版本不回写 → 水滴隐藏回退点选)
struct FrameReporter: ViewModifier {
    let index: Int
    let model: CandidateDropletModel

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("candBar")) } action: { _, new in
            model.noteCellFrame(index, new) // 写 @Published 触发水滴重算(布局本身不变,无循环)
        }
    }
}

/// 行 frame 回写(CI 折射的坐标映射基准)
struct RowFrameReporter: ViewModifier {
    let model: CandidateDropletModel

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect.self) { $0.frame(in: .named("candBar")) } action: { _, new in
            model.noteRowFrame(new)
        }
    }
}

private struct CandidateCell: View {
    let item: CandidateItem
    let number: String
    let active: Bool          // 选中(词加粗)
    var ghost = false         // 幽灵快照样式(强调色,仅水滴折射内可见)
    var gridCell = false
    var showsNumber = true
    var numberWidth: CGFloat = 8
    var horizontalPadding: CGFloat = 5
    var accentColor: Color = LiquidTheme.selection
    var accentDarkText = false
    var fontSize: Int? = nil
    var selection: CandidateSelectionModel = .shared

    private var textFontSize: Int { fontSize ?? UserPrefs.candidateFontSize }

    var body: some View {
        Group {
            if item.isPlaceholder {
                Text(item.text)
                    .font(.system(size: CGFloat(min(textFontSize, 13))))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, horizontalPadding)
                    .padding(.vertical, 4)
                    .frame(minWidth: gridCell ? 62 : 0, alignment: .leading)
            } else {
                HStack(spacing: 2) {
                    if showsNumber {
                        Text(number)
                            .font(.system(
                                size: number.count > 1 ? 9
                                    : (gridCell ? 10 : CGFloat(max(10, textFontSize - 6))),
                                weight: .semibold))
                            .foregroundStyle(ghost
                                ? AnyShapeStyle(.cyan)
                                : (active ? AnyShapeStyle(accentDarkText ? Color.black.opacity(0.65) : Color.white.opacity(0.75))
                                   : AnyShapeStyle(.secondary)))
                            .frame(width: numberWidth)
                            .baselineOffset(-1)
                            .modifier(CandidateRecommendationBadge(
                                visible: item.isAI, numbered: true,
                                color: active && !ghost ? (accentDarkText ? .black : .white) : accentColor))
                    }
                    Text(item.text)
                        .font(.system(size: CGFloat(textFontSize), weight: active || ghost ? .semibold : .regular))
                        .foregroundStyle(active && !ghost
                            ? AnyShapeStyle(accentDarkText ? Color.black : Color.white)
                            : AnyShapeStyle(.primary))
                        .fixedSize(horizontal: ghost, vertical: true)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 4)
                .frame(minWidth: gridCell ? 62 : 0, alignment: .leading)
                .background {
                    if active && !ghost {
                        FallbackBarPillView(selection: selection, color: accentColor)
                    }
                }
            }
        }
    }
}

private struct CandidateRecommendationBadge: ViewModifier {
    let visible: Bool
    let numbered: Bool
    let color: Color

    func body(content: Content) -> some View {
        content.overlay(alignment: numbered ? .bottom : .center) {
            if visible {
                Image(systemName: "sparkle")
                    .font(.system(size: 6, weight: .semibold))
                    .foregroundStyle(color)
                    .offset(y: numbered ? 5 : 0)
                    .accessibilityHidden(true)
            }
        }
    }
}

enum LiquidTheme {
    /// 图一未定义 accent 时的回退色 #0091FF
    static let selection = Color(red: 0.0, green: 145.0 / 255.0, blue: 1.0)
}

/// 水滴覆盖层(独立于玻璃条的宿主视图,可胀出条外;hitTest 全透传,事件归下层候选条)
struct DropletOverlayView: View {
    @ObservedObject var model: CandidateDropletModel
    var marginH: CGFloat
    var marginV: CGFloat

    /// 按压鼓起/松开回弹的过冲贝塞尔(材质反弹 cubic-bezier(0.3, 0.2, 0.2, 1.4),y1>1 过冲)。
    /// 挂在 press 变化上:抓取瞬间 press 0→1 与位置跳变同事务 → 鼓起与「游到按压处候选」一并走此曲线;
    /// 拖拽跟手期 press 恒为 1 不触发 → 位置保持 1:1 直跟不脱手。
    private static let pressCurve = Animation.timingCurve(0.3, 0.2, 0.2, 1.4, duration: 0.32)
    /// 非拖拽期的选中移动(←→/FM 重排): 条态过冲游动;网格态短滑无过冲(过冲会冲出滚动视口)
    private static let slideCurve = Animation.timingCurve(0.3, 0.2, 0.2, 1.4, duration: 0.28)
    private static let gridSlideCurve = Animation.easeOut(duration: 0.18)

    var body: some View {
        let _ = { // 交互期实际绘制值(渲染层真值);打字刷新期 body 高频重估,静默防刷屏
            if model.dragFraction != nil || model.press > 0 {
                DebugLog.log("水滴渲染 blobFrame=\(model.blobFrame.map { NSStringFromRect($0) } ?? "nil")")
            }
        }()
        ZStack(alignment: .topLeading) {
            if let f = model.blobFrame {
                blobGlass(f)
                if model.gridMode {
                    gridGhostCell() // 玻璃磨砂会糊掉底下的格内容,水滴上层重绘选中格(强调色)
                } else {
                    ghostRefracted(f)
                }
                blobDressing(f)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .offset(x: marginH, y: marginV) // 宿主覆盖全面板,内容坐标为玻璃条内坐标
        .allowsHitTesting(false)
        .animation(Self.pressCurve, value: model.press)
        // 位置动画: 条态过冲游动;网格态短滑(拖拽跟手中为 nil 直跟)
        .animation(model.dragFraction == nil ? (model.gridMode ? Self.gridSlideCurve : Self.slideCurve) : nil,
                   value: model.blobFrame?.origin)
    }

    /// 玻璃水滴本体(26+ 系统玻璃/<26 白色半透明)+ 投影
    @ViewBuilder private func blobGlass(_ f: CGRect) -> some View {
        Color.clear
            .glassEffect(.regular.interactive(), in: Capsule())
            .frame(width: f.width, height: f.height)
        .shadow(color: .black.opacity(0.22 * model.press), radius: 4 + 3 * model.press, y: 2)
        .offset(x: f.minX, y: f.minY)
    }

    /// 折射的幽灵层: 幽灵行(强调色)经 Metal lens 掩膜+折射,仅水滴内可见
    /// (构建期 default.metallib 缺失 → maskShader nil → 无此层,水滴退化为纯玻璃)
    @ViewBuilder private func ghostRefracted(_ f: CGRect) -> some View {
        if model.rowFrame.width > 0,
           let shader = DropletLens.maskShader(
            rect: CGRect(x: f.minX - model.rowFrame.minX, y: f.minY - model.rowFrame.minY,
                         width: f.width, height: f.height),
            refraction: (h: 10 * model.press, amount: -14 * model.press),
            layerSize: model.rowFrame.size) {
            CandidateBarView.ghostSnapshotRow(items: model.items,
                                              windowStart: model.fixedLensDragging ? model.dragWindowStart : 0)
                .layerEffect(shader, maxSampleOffset: DropletLens.maxSampleOffset)
                .offset(x: model.rowFrame.minX, y: model.rowFrame.minY)
                .allowsHitTesting(false)
        }
    }

    /// 网格态幽灵字: 选中格内容以强调色重绘在水滴上层,frame 对齐原格(同条态幽灵行,无折射)。
    /// 编号与格子一致用行内 1-8(全局序号键盘敲不出来,没意义);
    /// 必须带 gridCell: true 用网格样式——条态样式(字大/边距宽)塞进网格框会整体错位出框
    @ViewBuilder private func gridGhostCell() -> some View {
        if let cf = model.cellFrame,
           let item = model.items.first(where: { $0.index == model.selectedIndex }) {
            CandidateCell(item: item,
                          number: item.label.map(String.init) ?? "\(model.selectedIndex % 8 + 1)",
                          active: true, ghost: true, gridCell: true)
                .frame(width: cf.width, height: cf.height)
                .offset(x: cf.minX, y: cf.minY)
                .allowsHitTesting(false)
        }
    }

    /// 表面处理: 容器色 + 上缘高光(Kyant0 onDrawSurface/Highlight,强度随按压)
    @ViewBuilder private func blobDressing(_ f: CGRect) -> some View {
        Capsule()
            .fill(.white.opacity(0.08 * model.press))
            .overlay {
                Capsule().stroke(
                    LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 1)
                    .opacity(0.3 + 0.5 * model.press)
            }
            .frame(width: f.width, height: f.height)
            .offset(x: f.minX, y: f.minY)
    }
}

// MARK: - 展开网格(8 列 × ScrollView 滚动: 滚轮/滚动条,选中行越界自动滚入)

private struct CandidateGridView: View {
    var items: [CandidateItem]
    var selectedIndex: Int
    @ObservedObject var droplet: CandidateDropletModel // 格 frame 回写(水滴在网格态作选中指示,随 ←→↑↓ 游动)
    var selection: CandidateSelectionModel = .shared
    var disclosureMorph: CandidateDisclosureMorphModel = .shared
    var fontSize: Int = UserPrefs.candidateFontSize
    var contentWidth: CGFloat = CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH
    var maxPerRow = 6
    var minimumCellWidth: CGFloat? = nil
    var numberSlotWidth: CGFloat = 8
    var labelWidth: CGFloat = 8
    var accentColor: Color = LiquidTheme.selection
    var accentDarkText = false
    var grouped = false
    var expanded = false
    var barFirstRowCount = 0         // >0:首行是候选条那一行(前这么多格按候选条排法,词不换位)
    var onSelect: (Int) -> Void
    var onCollapse: () -> Void
    private let visibleRows = CandidatePanelLayout.visibleRows
    private var rowPitch: CGFloat { droplet.gridRowPitch } // 行距单一来源在模型(补发滚动也要用)

    var body: some View {
        let allRows = makeRows()
        VStack(spacing: 5) {
            if items.isEmpty {
                Text("此分类暂无候选")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !allRows.isEmpty {
                scrollGrid(allRows)
            }
        }
    }

    private func makeRows() -> [[CandidateItem]] {
        CandidateFlowLayout.gridRows(
            items: items, fontSize: fontSize, contentWidth: contentWidth,
            grouped: grouped, maxPerRow: maxPerRow,
            minimumCellWidth: minimumCellWidth, numberSlotWidth: numberSlotWidth,
            barFirstRowCount: barFirstRowCount)
    }

    private func cellWidth(for item: CandidateItem, barLayout: Bool = false) -> CGFloat {
        CandidateFlowLayout.gridCellWidth(
            for: item.text, fontSize: fontSize, contentWidth: contentWidth,
            grouped: grouped, minimumCellWidth: minimumCellWidth,
            numberSlotWidth: numberSlotWidth, barLayout: barLayout)
    }

    private func selectedCellRect(in allRows: [[CandidateItem]]) -> CGRect? {
        CandidateFlowLayout.selectedGridCellRect(
            in: allRows, selectedIndex: selectedIndex,
            fontSize: fontSize, contentWidth: contentWidth,
            grouped: grouped, minimumCellWidth: minimumCellWidth,
            numberSlotWidth: numberSlotWidth, barFirstRowCount: barFirstRowCount, rowPitch: rowPitch)
    }

    /// 真滚动容器: 鼠标滚轮与滚动条直接控制;←→↑↓ 移动选中时按行距绝对偏移滚到目标行。
    /// (ScrollViewReader.scrollTo 对 Grid 内容是空操作——实测日志证明 onChange 有触发但不滚动,
    ///  故用 ScrollPosition 按偏移量驱动,与视图 id 无关)
    private func scrollGrid(_ allRows: [[CandidateItem]]) -> some View {
        let targetRect = selectedCellRect(in: allRows)
        return ScrollView(.vertical) {
            VStack(spacing: 0) {
                ForEach(allRows.indices, id: \.self) { rowIndex in
                    let row = allRows[rowIndex]
                    HStack(spacing: 1) {
                        if grouped {
                            Text(row.first?.groupLabel ?? "")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .frame(width: 52, alignment: .center)
                        }
                        ForEach(row) { item in
                            if rowIndex == 0 {
                                gridCell(item, barLayout: barFirstRowCount > 0)
                                    .modifier(DisclosureRowCellMorph(index: item.index, morph: disclosureMorph))
                                    .onTapGesture { onSelect(item.index) }
                            } else {
                                gridCell(item, barLayout: false)
                                    .onTapGesture { onSelect(item.index) }
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    if rowIndex < allRows.count - 1 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.06))
                            .frame(height: 1)
                    }
                }
            }
            .padding(1)
            .background(alignment: .topLeading) {
                GridSelectionPillView(selection: selection, fallbackRect: targetRect,
                                      color: accentColor)
            }
        }
        .scrollPosition($droplet.gridScrollPosition)
        .scrollIndicators(.visible)
        .frame(height: CandidatePanelLayout.gridHeight)
        .onChange(of: targetRect, initial: true) { _, new in
            selection.syncGridRect(new)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("candBar")) } action: { _, new in
            if expanded && droplet.gridViewport != new { droplet.gridViewport = new }
        }
        .onChange(of: selectedIndex) { _, tgt in
            if expanded { scrollToSelectedRow(tgt, rows: allRows) }
        }
        .onChange(of: expanded, initial: true) { _, isExpanded in
            if isExpanded { scrollToSelectedRow(selectedIndex, rows: allRows, animated: false) }
        }
    }

    /// 边缘跟随: 选中行在可视窗口内不滚动;↓ 越出底行 → 贴底(只出新的一行),↑ 越出顶行 → 贴顶(只出旧的一行)
    private func scrollToSelectedRow(_ tgt: Int, rows: [[CandidateItem]], animated: Bool = true) {
        let row = rows.firstIndex { $0.contains { $0.index == tgt } } ?? 0
        var top = droplet.gridTopRow
        if row < top {
            top = row
        } else if row >= top + visibleRows {
            top = row - visibleRows + 1
        }
        droplet.gridTopRow = top
        let y = CGFloat(top) * rowPitch
        DebugLog.log("网格滚动跟随 top=\(top) y=\(Int(y))")
        withAnimation(animated ? .spring(response: 0.22, dampingFraction: 1) : nil) {
            droplet.gridScrollPosition.scrollTo(point: CGPoint(x: 0, y: y))
        }
    }

    private func gridCell(_ item: CandidateItem, barLayout: Bool = false) -> some View {
        let selected = item.index == selectedIndex
        let width = cellWidth(for: item, barLayout: barLayout)
        return HStack(spacing: 1) {
            Text(item.label.map(String.init) ?? " ")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(selected
                    ? AnyShapeStyle(accentDarkText ? Color.black.opacity(0.65) : Color.white.opacity(0.8))
                    : AnyShapeStyle(.secondary))
                .frame(width: labelWidth, alignment: .leading)
                .opacity(item.label == nil ? 0 : 1)
                .modifier(CandidateRecommendationBadge(
                    visible: item.isAI, numbered: item.label != nil,
                    color: selected ? (accentDarkText ? .black : .white) : accentColor))
            Text(item.text)
                .font(.system(size: CGFloat(fontSize), weight: selected ? .semibold : .regular))
                .foregroundStyle(selected
                    ? AnyShapeStyle(accentDarkText ? Color.black : Color.white)
                    : AnyShapeStyle(.primary))
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.75)
            if let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 9, weight: .regular))
                    .foregroundStyle(selected
                        ? AnyShapeStyle(accentDarkText ? Color.black.opacity(0.55) : Color.white.opacity(0.7))
                        : AnyShapeStyle(.tertiary))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.7)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 4)
        .frame(width: width, height: 28, alignment: .leading)
        // 高度必须固定: 行距/视口高/滚动偏移全按 rowPitch 闭合估算,idealHeight 不钉死会导致
        // 实际行距偏大 → 滚到底够不着最后一行、视口底部裁出半行(表现为候选词重叠)
        .contentShape(Rectangle())
    }
}

// MARK: - 液态玻璃候选窗(NSPanel)

final class CandidateWindowController: NSObject {
    /// IMK 会为多个客户端各建一个 controller，但候选窗必须全局唯一；
    /// 否则两个 controller 的 bar/grid 会叠在一起，看起来像“网格重复第一行”。
    static let shared = CandidateWindowController()

    static let marginH: CGFloat = 10
    static let marginV: CGFloat = 12
    private static let screenInset: CGFloat = 4
    private static let caretGap: CGFloat = 6

    private var panel: NSPanel?
    private var container: CandidatePanelContainer?
    private let selection = CandidateSelectionModel()
    private let disclosureMorph = CandidateDisclosureMorphModel()
    private var themeObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var onSelectCategory: (GridCategory) -> Void = { _ in }
    private var onSelectBar: (Int) -> Void = { _ in }
    private var onSelectGrid: (Int) -> Void = { _ in }
    private var onToggleExpand: () -> Void = {}
    private var lastCaret = NSRect.null
    private var pendingCaret: NSRect?
    private var replacementAnchor = NSRect.null
    private var recentClientCaret: (clientID: String, rect: NSRect, time: CFTimeInterval)?

    var hasValidAnchor: Bool { Self.screen(for: lastCaret) != nil }
    static func isValidCaret(_ caret: NSRect) -> Bool { screen(for: caret) != nil }
    /// 两个矩形是否落在同一文字行:竖向重叠 ≥ 较矮者的一半。只搭着一条边的不算
    /// (ZCode 编曲器把 firstRect 报在 y=160–178.5、line box 在 y=142–160.5,相差整一行)
    static func onSameLine(_ a: NSRect, _ b: NSRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap >= min(a.height, b.height) / 2
    }
    /// 候选窗某个状态(紧凑条 / 展开整板)该放文字行哪一侧:按该状态自己的高度判,行下放得下
    /// 就在行下,放不下才翻到行上;两侧都放不下取更宽裕的一侧。preferred = 同一状态内上次的
    /// 方向(粘滞,防打字途中来回翻),只要还放得下就保持。返回 true = 行上
    static func prefersAbove(roomBelow: CGFloat, roomAbove: CGFloat, height: CGFloat,
                             preferred: Bool? = nil) -> Bool {
        let fitsBelow = roomBelow >= height
        let fitsAbove = roomAbove >= height
        if let preferred {
            if preferred, fitsAbove { return true }
            if !preferred, fitsBelow { return false }
        }
        if fitsBelow != fitsAbove { return !fitsBelow }
        return fitsBelow ? false : roomAbove > roomBelow
    }
    /// 条与整板在同一侧时过渡期间的窗口 origin.y(reveal 0 = 紧凑条,1 = 展开整板):只变高度——
    /// 行下 = 顶边钉住往下长(不越过屏幕物理底缘),行上 = 底边钉住往上长
    static func disclosureOriginY(compactY: CGFloat, edge: CGFloat, growsUp: Bool,
                                  height: CGFloat, floor: CGFloat) -> CGFloat {
        if growsUp { return edge }
        return max(edge - height, floor)
    }
    /// 条与整板不在同一侧(条在行下、整板翻到行上)的过渡 origin.y:底缘随 reveal 从条底滑到行上方的
    /// 整板底缘,高度同时从紧凑条长到整板(Placement.visibleFrame 里与同侧共用同一条高度插值)。
    /// 2026-12-24 的两段式版本 flipDisclosureFrame 装机后被用户否决,未接线
    static func flipDisclosureOriginY(compactY: CGFloat, edge: CGFloat, reveal: CGFloat) -> CGFloat {
        compactY + (edge - compactY) * reveal
    }
    /// 【未接线】条与整板不在同一侧(条在行下、整板翻到行上)的两段式过渡几何(2026-12-24「跳」):reveal 的前半 =
    /// 窗口保持紧凑条的高度、从条位整体平移到整板里首行的位置(顶边底边一起走,途中只露出首行);
    /// 后半 = 顶边钉住、底边落到整板底缘,长高露出下面的行。内容要么整体平移、要么静止只长裁剪窗——
    /// 单段插值(底缘滑 + 同时长高)会让钉在顶边的内容 130ms 内挪 200pt,每帧正好跨一整行,
    /// 下一行的词接在上一行原位,看着就是词在闪跳
    static func flipDisclosureFrame(compactY: CGFloat, edge: CGFloat, compactHeight: CGFloat,
                                    disclosureHeight: CGFloat, reveal: CGFloat,
                                    scale: CGFloat) -> (originY: CGFloat, height: CGFloat) {
        let slideTarget = edge + disclosureHeight          // 首行(候选条那一行)落位后的 origin.y
        let share = CGFloat(DisclosureCurve.flipSlideShare)
        if reveal <= share {
            let travel = (slideTarget - compactY) * max(0, reveal) / share
            return (compactY + (travel * scale).rounded() / scale, compactHeight)
        }
        let grown = (reveal - share) / (1 - share)         // 展开过冲时 >1,顶边不动、继续长一点
        let height = ((compactHeight + disclosureHeight * grown) * scale).rounded() / scale
        return (slideTarget + compactHeight - height, height)
    }
    /// 计算宿主 `firstRect` 相对同字符位置 `lineBox` 的竖向偏差比例：
    /// 正常宿主两者同行返回 0；ZCode 等宿主将 `firstRect` 报高一整行时返回 ≈ -1.0；
    /// 跨多行/无关矩形返回 nil（不误校准）。
    static func firstRectVerticalBiasRatio(firstRect: NSRect, lineBox: NSRect) -> CGFloat? {
        guard isValidCaret(firstRect), isValidCaret(lineBox), firstRect.height > 0 else { return nil }
        if onSameLine(firstRect, lineBox) { return 0 }
        let dy = lineBox.minY - firstRect.minY
        let minH = min(firstRect.height, lineBox.height)
        let maxH = max(firstRect.height, lineBox.height)
        guard dy < 0, abs(dy) >= minH * 0.5, abs(dy) <= maxH * 1.6 else { return nil }
        return dy / firstRect.height
    }

    static func applyingVerticalBias(_ firstRect: NSRect, ratio: CGFloat) -> NSRect {
        guard ratio != 0 else { return firstRect }
        var adjusted = firstRect
        adjusted.origin.y += firstRect.height * ratio
        return adjusted
    }

    /// 当 `marked.location > 0` 且 `attributes(forCharacterIndex: marked.location)` 返回零矩形时，
    /// 判断 `attributes(forCharacterIndex: 0)` 返回的 `line0` 是否实际代表当前组词行（如 Terminal.app
    /// 将 `attributes(forCharacterIndex:)` 视为相对 markedText 的 0 起点偏移），且 `markedFirst`
    /// 相对 `line0` 向上偏了约一行（dy < 0，绝不误伤多行文档中位于上方的文档首行 `dy > 0`）。
    static func resolveBiasedMarkedFirst(
        markedFirst: NSRect,
        line0: NSRect
    ) -> (corrected: NSRect, ratio: CGFloat)? {
        guard isValidCaret(markedFirst), isValidCaret(line0) else { return nil }
        let maxHorizontalDrift = max(24, markedFirst.height * 2)
        guard abs(line0.minX - markedFirst.minX) <= maxHorizontalDrift else { return nil }
        guard let ratio = firstRectVerticalBiasRatio(firstRect: markedFirst, lineBox: line0),
              ratio < 0 else { return nil }
        let corrected = NSRect(x: markedFirst.minX, y: line0.minY,
                               width: line0.width, height: line0.height)
        return (corrected, ratio)
    }
    /// 组词期间锚点钉住:插入点随拼音前移、宿主文本框滚动都会让光标矩形瞬移,
    /// 苹果官方的候选窗组词期间不跟光标——钉在组词开始的位置,组词结束才解钉
    var anchorPinned = false
    private var lastAnchorClientID = ""
    private var placement: Placement?
    private var reveal: CGFloat = 0
    private var motion: DisclosureMotion?
    private var displayLink: CADisplayLink?

    private struct Placement: Equatable {
        let layout: CandidatePanelLayout
        var left: CGFloat
        let edge: CGFloat              // 展开态锚边:growsUp 时为底缘(输入行上方),否则为顶缘(输入行下方)
        let compactY: CGFloat          // reveal=0 时紧凑条的 origin.y(条按自己的高度定方向,默认行下)
        let compactGrowsUp: Bool       // 紧凑条是否在行上
        let floor: CGFloat             // 可用区下沿(屏幕物理底缘+4)
        let growsUp: Bool              // 展开整板是否在行上(行下放不下整板)
        let scale: CGFloat
        /// 条与整板不在文字行同一侧(只可能是条下、整板上:整板放得下行下则条必然也放得下)
        var flipsSide: Bool { compactGrowsUp != growsUp }
        func growsUp(forExpanded: Bool) -> Bool { forExpanded ? growsUp : compactGrowsUp }

        func visibleFrame(reveal: CGFloat) -> NSRect {
            let height = layout.compactHeight + (layout.disclosureHeight * reveal * scale).rounded() / scale
            if flipsSide {
                // 不同侧:底缘从条底滑到行上方的整板底缘,同时长高——单段,与同侧同一套弹簧和时长。
                // 两段式(先保持条高整体平移、再钉住顶边长高)2026-12-24 装机后被用户否决,见 flipDisclosureFrame
                return NSRect(x: left,
                              y: CandidateWindowController.flipDisclosureOriginY(compactY: compactY, edge: edge, reveal: reveal),
                              width: layout.width, height: height)
            }
            return NSRect(x: left,
                          y: CandidateWindowController.disclosureOriginY(compactY: compactY, edge: edge, growsUp: growsUp,
                                                                         height: height, floor: floor),
                          width: layout.width, height: height)
        }
    }

    private struct DisclosureMotion {
        let from: CGFloat
        let to: CGFloat
        let duration: CFTimeInterval
        var start: CFTimeInterval?   // displayLink 首次回调时才起跑
    }

    private struct ContentSignature: Equatable {
        let barItems: [CandidateItem]
        let barSelectedIndex: Int
        let barItemLimit: Int
        let gridItems: [CandidateItem]
        let gridSelectedIndex: Int
        let expanded: Bool
        let selectedCategory: GridCategory
        let gridGrouped: Bool
        let symbolGrid: Bool
        let nameGrid: Bool
        let barFirstRowCount: Int
    }
    private var lastSignature: ContentSignature?

    var onFrameChange: ((NSRect?) -> Void)?
    var isVisible: Bool { panel?.isVisible ?? false }
    /// 收起动画进行中(目标为 0 且还没落位)
    var isCollapsing: Bool { motion?.to == 0 && reveal > 0 }

    private func ensurePanel() -> (NSPanel, CandidatePanelContainer) {
        if let panel, let container { return (panel, container) }
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true

        let barRoot = CandidateBarView(
            barItems: [], barSelectedIndex: 0,
            gridItems: [], gridSelectedIndex: 0,
            expanded: false,
            droplet: CandidateDropletModel.shared,
            selection: selection,
            disclosureMorph: disclosureMorph,
            onSelectCategory: { [weak self] category in self?.onSelectCategory(category) },
            onSelectBar: { [weak self] idx in self?.onSelectBar(idx) },
            onSelectGrid: { [weak self] idx in self?.onSelectGrid(idx) },
            onToggleExpand: { [weak self] in self?.onToggleExpand() })
        let content = CandidatePanelContainer(root: barRoot)
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in
                self?.refreshSystemAppearance()
            }
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.refreshSystemAppearance() }
        }
        window.contentView = content
        container = content
        panel = window
        return (window, content)
    }

    private func refreshSystemAppearance() {
        AccentStore.shared.refresh()
        let appearance = NSApp.effectiveAppearance
        panel?.appearance = appearance
        container?.applyAppearance(appearance)
        if let container, container.host.window != nil {
            container.host.needsDisplay = true
            container.host.needsLayout = true
        }
    }

    /// 显示/刷新候选窗。caretRect: 屏幕坐标矩形(AppKit 底左原点);null 时回退底部居中。
    func show(barItems: [CandidateItem], barSelectedIndex: Int, barItemLimit: Int = 8,
              gridItems: [CandidateItem], gridSelectedIndex: Int,
              expanded: Bool,
              droplet: CandidateDropletModel,
              caretRect: NSRect,
              refreshAnchor: Bool = true,
              selectedCategory: GridCategory = .frequency,
              gridGrouped: Bool = false, symbolGrid: Bool = false, nameGrid: Bool = false,
              barFirstRowCount: Int = 0,
              onSelectCategory: @escaping (GridCategory) -> Void = { _ in },
              onSelectBar: @escaping (Int) -> Void,
              onSelectGrid: @escaping (Int) -> Void,
              onToggleExpand: @escaping () -> Void = {}) {
        let (panel, container) = ensurePanel()
        refreshSystemAppearance()
        self.onSelectCategory = onSelectCategory
        self.onSelectBar = onSelectBar
        self.onSelectGrid = onSelectGrid
        self.onToggleExpand = onToggleExpand
        let disclosureChanging = lastSignature?.expanded != expanded
        let prevSignature = lastSignature
        let wasVisible = panel.isVisible

        if refreshAnchor || !hasValidAnchor {
            updateAnchor(caretRect)
            if Self.screen(for: lastCaret) == nil,
               let recent = recentClientCaret,
               recent.clientID == lastAnchorClientID,
               CACurrentMediaTime() - recent.time <= 30,
               Self.screen(for: recent.rect) != nil {
                lastCaret = recent.rect
            }
        }
        // 方向粘滞只在同一状态内生效(打字途中不来回翻);展开/收起是状态切换,条和整板
        // 各按自己的高度重新判方向
        let sameState = panel.isVisible && lastSignature?.expanded == expanded
        let nextPlacement = Self.place(
            at: lastCaret,
            hasCategoryFooter: !symbolGrid && !nameGrid,
            expanded: expanded,
            preferredGrowsUp: sameState ? placement?.growsUp(forExpanded: expanded) : nil)
        let signature = ContentSignature(
            barItems: barItems, barSelectedIndex: barSelectedIndex,
            barItemLimit: barItemLimit,
            gridItems: gridItems, gridSelectedIndex: gridSelectedIndex,
            expanded: expanded,
            selectedCategory: selectedCategory,
            gridGrouped: gridGrouped,
            symbolGrid: symbolGrid,
            nameGrid: nameGrid,
            barFirstRowCount: barFirstRowCount)
        if signature != lastSignature || placement?.layout != nextPlacement.layout
            || placement?.growsUp(forExpanded: expanded) != nextPlacement.growsUp(forExpanded: expanded) {
            if disclosureChanging && wasVisible {
                if expanded {
                    let contentWidth = nextPlacement.layout.width - 2 * CandidatePanelLayout.insetH
                    let maxPerRow = symbolGrid ? 10 : 6
                    let minCellWidth: CGFloat? = symbolGrid ? 28 : nil
                    let numberSlotWidth: CGFloat = symbolGrid ? 12 : 8
                    let rows = CandidateFlowLayout.gridRows(
                        items: gridItems, fontSize: nextPlacement.layout.fontSize,
                        contentWidth: contentWidth, grouped: gridGrouped,
                        maxPerRow: maxPerRow, minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth, barFirstRowCount: barFirstRowCount)
                    let targetGridRect = CandidateFlowLayout.selectedGridCellRect(
                        in: rows, selectedIndex: gridSelectedIndex,
                        fontSize: nextPlacement.layout.fontSize,
                        contentWidth: contentWidth, grouped: gridGrouped,
                        minimumCellWidth: minCellWidth, numberSlotWidth: numberSlotWidth,
                        barFirstRowCount: barFirstRowCount)
                    selection.beginExpandMorph(targetGridRect: targetGridRect, reveal: reveal)
                    disclosureMorph.begin(
                        barItems: prevSignature?.barItems ?? barItems,
                        barSelectedIndex: prevSignature?.barSelectedIndex ?? barSelectedIndex,
                        barFrames: selection.currentBarFrames,
                        barTexts: selection.currentBarTexts,
                        gridRow0: rows.first ?? [],
                        fontSize: nextPlacement.layout.fontSize,
                        panelWidth: nextPlacement.layout.width,
                        itemLimit: prevSignature?.barItemLimit ?? barItemLimit,
                        grouped: gridGrouped,
                        symbolGrid: symbolGrid,
                        nameGrid: nameGrid,
                        barFirstRowCount: barFirstRowCount,
                        minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth,
                        gridTopRow: 0,
                        reveal: reveal)
                } else if reveal > 0 {
                    selection.beginCollapseMorph(gridTopRow: droplet.gridTopRow,
                                                 targetBarIndex: barSelectedIndex,
                                                 reveal: reveal)
                    let root = container.host.rootView
                    let contentWidth = nextPlacement.layout.width - 2 * CandidatePanelLayout.insetH
                    let maxPerRow = root.symbolGrid ? 10 : 6
                    let minCellWidth: CGFloat? = root.symbolGrid ? 28 : nil
                    let numberSlotWidth: CGFloat = root.symbolGrid ? 12 : 8
                    let currentRows = CandidateFlowLayout.gridRows(
                        items: root.gridItems, fontSize: nextPlacement.layout.fontSize,
                        contentWidth: contentWidth, grouped: root.gridGrouped,
                        maxPerRow: maxPerRow, minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth, barFirstRowCount: root.barFirstRowCount)
                    disclosureMorph.begin(
                        barItems: barItems,
                        barSelectedIndex: barSelectedIndex,
                        barFrames: selection.currentBarFrames,
                        barTexts: selection.currentBarTexts,
                        gridRow0: currentRows.first ?? [],
                        fontSize: nextPlacement.layout.fontSize,
                        panelWidth: nextPlacement.layout.width,
                        itemLimit: barItemLimit,
                        grouped: root.gridGrouped,
                        symbolGrid: root.symbolGrid,
                        nameGrid: root.nameGrid,
                        barFirstRowCount: root.barFirstRowCount,
                        minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth,
                        gridTopRow: droplet.gridTopRow,
                        reveal: reveal)
                }
            } else if !disclosureChanging && motion != nil && disclosureMorph.isActive {
                if expanded && gridItems != prevSignature?.gridItems {
                    let contentWidth = nextPlacement.layout.width - 2 * CandidatePanelLayout.insetH
                    let maxPerRow = symbolGrid ? 10 : 6
                    let minCellWidth: CGFloat? = symbolGrid ? 28 : nil
                    let numberSlotWidth: CGFloat = symbolGrid ? 12 : 8
                    let rows = CandidateFlowLayout.gridRows(
                        items: gridItems, fontSize: nextPlacement.layout.fontSize,
                        contentWidth: contentWidth, grouped: gridGrouped,
                        maxPerRow: maxPerRow, minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth, barFirstRowCount: barFirstRowCount)
                    disclosureMorph.refreshForMidFlightUpdate(
                        gridRow0: rows.first ?? [],
                        fontSize: nextPlacement.layout.fontSize,
                        panelWidth: nextPlacement.layout.width,
                        grouped: gridGrouped,
                        symbolGrid: symbolGrid,
                        nameGrid: nameGrid,
                        barFirstRowCount: barFirstRowCount,
                        minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth,
                        gridTopRow: droplet.gridTopRow,
                        reveal: reveal)
                } else if !expanded && reveal > 0 && barItems != prevSignature?.barItems {
                    let root = container.host.rootView
                    let contentWidth = nextPlacement.layout.width - 2 * CandidatePanelLayout.insetH
                    let maxPerRow = root.symbolGrid ? 10 : 6
                    let minCellWidth: CGFloat? = root.symbolGrid ? 28 : nil
                    let numberSlotWidth: CGFloat = root.symbolGrid ? 12 : 8
                    let currentRows = CandidateFlowLayout.gridRows(
                        items: root.gridItems, fontSize: nextPlacement.layout.fontSize,
                        contentWidth: contentWidth, grouped: root.gridGrouped,
                        maxPerRow: maxPerRow, minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth, barFirstRowCount: root.barFirstRowCount)
                    disclosureMorph.refreshForMidFlightUpdate(
                        barItems: barItems,
                        barSelectedIndex: barSelectedIndex,
                        barFrames: selection.currentBarFrames,
                        barTexts: selection.currentBarTexts,
                        gridRow0: currentRows.first ?? [],
                        fontSize: nextPlacement.layout.fontSize,
                        panelWidth: nextPlacement.layout.width,
                        itemLimit: barItemLimit,
                        grouped: root.gridGrouped,
                        symbolGrid: root.symbolGrid,
                        nameGrid: root.nameGrid,
                        barFirstRowCount: root.barFirstRowCount,
                        minimumCellWidth: minCellWidth,
                        numberSlotWidth: numberSlotWidth,
                        gridTopRow: droplet.gridTopRow,
                        reveal: reveal)
                }
            }
            var root = container.host.rootView
            root.barItems = barItems
            root.barSelectedIndex = barSelectedIndex
            root.barItemLimit = barItemLimit
            // 收起过渡期间(reveal>0)视图仍停在网格,落位后由 discardClippedGrid 换回条行
            root.expanded = expanded || reveal > 0
            root.layout = nextPlacement.layout
            root.droplet = droplet
            root.symbolGrid = symbolGrid
            root.nameGrid = nameGrid
            if expanded || reveal == 0 {
                root.gridItems = expanded ? gridItems : []
                root.gridSelectedIndex = gridSelectedIndex
                root.selectedCategory = selectedCategory
                root.gridGrouped = gridGrouped
                root.barFirstRowCount = barFirstRowCount
            }
            container.host.rootView = root
        }

        let visibleBarCount = CandidateBarMetrics.fittingCount(
            barItems, width: nextPlacement.layout.width,
            fontSize: nextPlacement.layout.fontSize, itemLimit: barItemLimit)
        let visibleBarItems = Array(barItems.prefix(visibleBarCount))
        if !expanded && reveal == 0 {
            let isPlaceholder = barItems.indices.contains(barSelectedIndex)
                ? barItems[barSelectedIndex].isPlaceholder : true
            selection.syncBar(selectedIndex: barSelectedIndex,
                              validTexts: visibleBarItems.map(\.text),
                              isPlaceholder: isPlaceholder, panelVisible: wasVisible)
        }

        let disclosureChanged = disclosureChanging
        lastSignature = signature
        placement = nextPlacement
        if disclosureChanged {
            // 过渡时不要摘挂 contentView 去重建玻璃节点(2026-12-24 A/B 录屏):摘挂的瞬间窗口服务端会把
            // 上一状态的内容快照当残影甩出约 4 帧——展开起步 = 旧条行胶囊的蓝色虚影,收起落位 = 旧网格一行。
            // 幽灵网格由静止态钳高(applyViewport(resting:)) + 逐帧提交防住,已验证不再需要重建
            setExpanded(expanded, in: panel)
        }
        updateViewport()
        if !panel.isVisible {
            panel.orderFront(nil)
            onFrameChange?(nextPlacement.visibleFrame(reveal: reveal))
        }
        droplet.suppressed = true
        droplet.applyLayout(items: visibleBarItems, barGlassHeight: nextPlacement.layout.compactHeight,
                            selectedIndex: visibleBarItems.isEmpty ? 0
                                : max(0, min(barSelectedIndex, visibleBarItems.count - 1)),
                            expanded: expanded)
        droplet.applyPanelGeometry(originX: panel.frame.origin.x)
        if disclosureChanged {
            DebugLog.log("候选窗展开=\(expanded) 整板向上=\(nextPlacement.growsUp) 条向上=\(nextPlacement.compactGrowsUp) 可见范围=\(NSStringFromRect(nextPlacement.visibleFrame(reveal: reveal)))")
        }
    }

    func setAnchorClient(_ identifier: String, preservePinnedAnchor: Bool = false) {
        guard identifier != lastAnchorClientID else { return }
        lastAnchorClientID = identifier
        // 组词期间若 Electron/Chromium 中途变了 clientID(2026-12-24 08:05:23 日志实锤:
        // 同一组词 'lan se xuan' 内锚点被清空跳到行尾 +54/+94pt),保留已钉住的有效锚点
        if preservePinnedAnchor && anchorPinned && hasValidAnchor {
            return
        }
        pendingCaret = nil
        replacementAnchor = .null
        recentClientCaret = nil
        lastCaret = .null
        anchorPinned = false
    }

    /// ⌘A 原地打字替换时锁住当前组词起始锚点，防止 Electron/Chromium
    /// 在异步重排完成前返回旧串末尾的右偏光标坐标导致候选窗右漂。
    func beginInPlaceReplacement() {
        if Self.screen(for: lastCaret) != nil {
            replacementAnchor = lastCaret
            pendingCaret = nil
        }
    }

    private static func screen(for caret: NSRect) -> NSScreen? {
        guard !caret.isNull, caret.origin != .zero,
              caret.origin.x.isFinite, caret.origin.y.isFinite,
              (0..<4000).contains(caret.size.width),
              caret.size.height >= 4, caret.size.height < 200 else { return nil }
        let point = NSPoint(x: caret.minX, y: caret.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }),
              caret.origin != screen.frame.origin else { return nil }
        return screen
    }

    /// expanded = 这次要显示的状态(条 / 整板),方向粘滞 preferredGrowsUp 只对同一状态生效
    private static func place(
        at caret: NSRect,
        hasCategoryFooter: Bool,
        expanded: Bool,
        preferredGrowsUp: Bool? = nil
    ) -> Placement {
        let screen = screen(for: caret) ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let scale = screen?.backingScaleFactor ?? 1
        let available = visible.insetBy(dx: marginH + screenInset, dy: marginV + screenInset)
        let width = min(CandidatePanelLayout.preferredWidth, available.width)
        let layout = CandidatePanelLayout(width: width, hasCategoryFooter: hasCategoryFooter)
        let left = caret.isNull ? available.midX - width / 2 : caret.minX
        // 条顶缘落在输入行下方 6pt。前提:caret 必须是真实文字行(InputController.caretRect 在宿主
        // 把 firstRect 报高一行时取 line box / 按 clientID 校准)——行取错时 6/12pt、钉底都会压到真实文字上
        let below = caret.minY - caretGap
        let above = caret.maxY + caretGap
        // 托底 = 屏幕物理底缘(可视区会把程序坞算成不可用,而输入行贴着坞时下方只剩十几 pt——
        // 候选窗压坞是 macOS 常态,不然下方空间永远用不上)
        let screenBottom = (screen?.frame.minY ?? 0) + screenInset
        let roomBelow = below - screenBottom
        let roomAbove = available.maxY - above
        // 条和展开整板各按自己的高度定方向:条在行下放得下就在行下;整板(含分类脚注)在行下
        // 放不下就翻到行上。此前只按条判一次并粘住,贴屏底的输入框里展开只能往下长出屏幕底
        // (窗口底到 y=-8)、还盖住文字行——2026-12-24 用户拿旧版录屏要求「改成这样」
        // (条在文字下方、整板在输入框上方)
        let compactGrowsUp = caret.isNull ? true
            : prefersAbove(roomBelow: roomBelow, roomAbove: roomAbove, height: layout.compactHeight,
                           preferred: expanded ? nil : preferredGrowsUp)
        let growsUp = caret.isNull ? true
            : prefersAbove(roomBelow: roomBelow, roomAbove: roomAbove, height: layout.fullHeight,
                           preferred: expanded ? preferredGrowsUp : nil)
        let edge: CGFloat
        if growsUp {
            let preferred = caret.isNull ? visible.minY + 60 : above
            edge = min(max(preferred, available.minY), max(available.minY, available.maxY - layout.fullHeight))
        } else {
            edge = min(below, available.maxY)
        }
        let compactY: CGFloat
        if compactGrowsUp {
            let preferred = caret.isNull ? visible.minY + 60 : above
            compactY = min(max(preferred, available.minY),
                           max(available.minY, available.maxY - layout.compactHeight))
        } else {
            compactY = max(min(below, available.maxY) - layout.compactHeight, screenBottom)
        }
        return Placement(layout: layout,
                         left: (min(max(left, available.minX), available.maxX - width) * scale).rounded() / scale,
                         edge: (edge * scale).rounded() / scale,
                         compactY: (compactY * scale).rounded() / scale,
                         compactGrowsUp: compactGrowsUp,
                         floor: screenBottom,
                         growsUp: growsUp, scale: scale)
    }

    func resetAnchor() {
        lastCaret = .null
        pendingCaret = nil
        anchorPinned = false
    }

    private func updateAnchor(_ candidate: NSRect) {
        // 组词期间钉住:光标矩形随拼音增长/文本框滚动而瞬移(实测 loc=47 时 X 1192→519),
        // 不跟——除非现有锚点已失效(换屏/离屏)
        if anchorPinned, Self.screen(for: lastCaret) != nil { return }
        let previousScreen = Self.screen(for: lastCaret)
        guard let currentScreen = Self.screen(for: candidate) else {
            pendingCaret = nil
            if previousScreen == nil { lastCaret = .null }
            return
        }
        if let anchorScreen = Self.screen(for: replacementAnchor), anchorScreen == currentScreen {
            if abs(candidate.minX - replacementAnchor.minX) <= 16,
               abs(candidate.midY - replacementAnchor.midY) <= 32 {
                replacementAnchor = .null
            } else if candidate.minX > replacementAnchor.minX + 16,
                      abs(candidate.midY - replacementAnchor.midY) <= 32 {
                lastCaret = replacementAnchor
                pendingCaret = nil
                return
            } else {
                replacementAnchor = .null
            }
        }
        if panel?.isVisible == true,
           currentScreen == previousScreen,
           abs(candidate.minX - lastCaret.minX) > 120 || abs(candidate.midY - lastCaret.midY) > 64 {
            guard let pendingCaret, Self.screen(for: pendingCaret) == currentScreen,
                  abs(candidate.minX - pendingCaret.minX) <= 64,
                  abs(candidate.midY - pendingCaret.midY) <= 32 else {
                self.pendingCaret = candidate
                return
            }
        }
        pendingCaret = nil
        lastCaret = candidate
        if !lastAnchorClientID.isEmpty {
            recentClientCaret = (clientID: lastAnchorClientID, rect: candidate, time: CACurrentMediaTime())
        }
    }

    private func setExpanded(_ expanded: Bool, in panel: NSPanel) {
        let target: CGFloat = expanded ? 1 : 0
        let distance = abs(reveal - target)
        guard panel.isVisible, distance > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            DebugLog.log("展开动画跳过: visible=\(panel.isVisible) distance=\(distance) reduceMotion=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)")
            stopAnimation()
            reveal = target
            if target == 1 {
                selection.finishExpandDisclosure()
                disclosureMorph.finish()
            } else {
                discardClippedGrid()
            }
            return
        }
            // 时钟不在这里起步:displayLink 首次回调会晚到(主线程正布局新网格),
            // 由 advanceDisclosure 的首帧起跑,保证动画从 from 开始一帧不吞
            motion = DisclosureMotion(from: reveal, to: target,
                                      duration: DisclosureCurve.duration(for: Double(distance), expanding: expanded))
            DebugLog.log("展开动画启动 \(motion!.from)→\(motion!.to) duration=\(String(format: "%.0f", motion!.duration * 1000))ms")
            if displayLink == nil {
                let link = panel.displayLink(target: self, selector: #selector(advanceDisclosure(_:)))
                displayLink = link
                link.add(to: .main, forMode: .common)
            }
        }

        @objc private func advanceDisclosure(_ link: CADisplayLink) {
            guard var step = motion else { return }
            let frameStep = link.duration > 0 ? link.duration : (1.0 / 60.0)
            let progress = DisclosureCurve.progress(start: &step.start, now: CACurrentMediaTime(),
                                                   duration: step.duration,
                                                   initialStep: frameStep)
            motion = step
            let expanding = step.to > step.from
            let eased = DisclosureCurve.ease(progress)
            reveal = step.from + (step.to - step.from) * eased
            // 收起不过冲:弹簧首次落到 0 就截停(窗口不能比紧凑条更矮),软着陆后立即换回条行;
            // 展开保留 ~2% 过冲的落定感
            let collapseArrived = step.to < step.from && reveal <= 0
            if collapseArrived { reveal = 0 }
            selection.updateDisclosure(reveal: reveal)
            disclosureMorph.update(reveal: reveal)
            updateViewport()
            DebugLog.log("reveal tick progress=\(String(format: "%.2f", progress)) reveal=\(String(format: "%.2f", reveal))")
            // 落定即结束:曲线尾部剩余位移已不足半像素,再走完尾巴只会让收起末尾停在网格首行上空等几帧。
            // 展开要等过冲峰值过后才允许提前落定,否则刚越过目标就被截停,弹簧的回落播不出来
            let overshootPending = expanding && progress < DisclosureCurve.peakAt
            if progress == 1 || collapseArrived
                || DisclosureCurve.settled(remaining: abs(step.to - reveal),
                                           distance: Double(placement?.layout.disclosureHeight ?? 0),
                                           overshootPending: overshootPending) {
                reveal = step.to
                selection.updateDisclosure(reveal: reveal)
                disclosureMorph.update(reveal: reveal)
                stopAnimation()
                // 先换内容再一次性提交:落定帧把最终几何与条行内容在同一个服务端事务里落地
                if reveal == 0 {
                    discardClippedGrid()
                } else {
                    selection.finishExpandDisclosure()
                    disclosureMorph.finish()
                }
                updateViewport(final: true)
            }
        }

        private func stopAnimation() {
            displayLink?.invalidate()
            displayLink = nil
            motion = nil
        }

        /// 收起动画落到位(reveal=0)后网格才让位给条行:与展开对称——
        /// 展开"先换行后生长",收起"先收缩后换行",两个方向都只有高度在动
        private func discardClippedGrid() {
            guard reveal == 0, let host = container?.host, host.rootView.expanded else { return }
            let root = host.rootView
            let visibleBarCount = CandidateBarMetrics.fittingCount(
                root.barItems, width: root.layout.width,
                fontSize: root.layout.fontSize, itemLimit: root.barItemLimit)
            let visibleBarTexts = Array(root.barItems.prefix(visibleBarCount)).map(\.text)
            let isPlaceholder = root.barItems.indices.contains(root.barSelectedIndex)
                ? root.barItems[root.barSelectedIndex].isPlaceholder : true
            selection.finishCollapseToBar(barSelectedIndex: root.barSelectedIndex,
                                          validTexts: visibleBarTexts,
                                          isPlaceholder: isPlaceholder)
            disclosureMorph.reset()
        host.rootView.gridItems = []
        host.rootView.expanded = false
    }

        /// 收起动画已启动时,把仍在屏上的网格换成新候选——网格选字后剩余拼音的候选。
        /// 须与启动收起在同一轮运行循环内调用:收起第一帧画出的就是新候选,不再先缩旧网格再换行。
        /// 同时按新候选重新武装选中胶囊与首行横移/| ▾ 动画,避免落位前一帧仍是宽格、下一帧瞬切条行。
        func replaceCollapsingGrid(items: [CandidateItem], selectedIndex: Int,
                                   selectedCategory: GridCategory, gridGrouped: Bool) {
            guard isCollapsing, let host = container?.host, host.rootView.expanded else { return }
            var root = host.rootView
            let contentWidth = root.layout.width - 2 * CandidatePanelLayout.insetH
            let maxPerRow = root.symbolGrid ? 10 : 6
            let minCellWidth: CGFloat? = root.symbolGrid ? 28 : nil
            let numberSlotWidth: CGFloat = root.symbolGrid ? 12 : 8
            let rows = CandidateFlowLayout.gridRows(
                items: items, fontSize: root.layout.fontSize,
                contentWidth: contentWidth, grouped: gridGrouped,
                maxPerRow: maxPerRow, minimumCellWidth: minCellWidth,
                numberSlotWidth: numberSlotWidth, barFirstRowCount: root.barFirstRowCount)
            let targetGridRect = CandidateFlowLayout.selectedGridCellRect(
                in: rows, selectedIndex: selectedIndex,
                fontSize: root.layout.fontSize, contentWidth: contentWidth,
                grouped: gridGrouped, minimumCellWidth: minCellWidth,
                numberSlotWidth: numberSlotWidth, barFirstRowCount: root.barFirstRowCount)
            let visibleBarCount = CandidateBarMetrics.fittingCount(
                root.barItems, width: root.layout.width,
                fontSize: root.layout.fontSize, itemLimit: root.barItemLimit)
            let visibleBarTexts = Array(root.barItems.prefix(visibleBarCount)).map(\.text)
            let barFrames = (selection.currentBarTexts == visibleBarTexts && !selection.currentBarFrames.isEmpty)
                ? selection.currentBarFrames
                : CandidateDisclosureMorphModel.estimatedBarFrames(
                    items: root.barItems, selectedIndex: root.barSelectedIndex,
                    fontSize: root.layout.fontSize, panelWidth: root.layout.width,
                    itemLimit: root.barItemLimit)
            selection.beginCollapseMorph(
                fromGridRect: targetGridRect,
                toBarRect: barFrames[root.barSelectedIndex],
                reveal: reveal)
            disclosureMorph.reset()
            disclosureMorph.begin(
                barItems: root.barItems,
                barSelectedIndex: root.barSelectedIndex,
                barFrames: barFrames,
                barTexts: visibleBarTexts,
                gridRow0: rows.first ?? [],
                fontSize: root.layout.fontSize,
                panelWidth: root.layout.width,
                itemLimit: root.barItemLimit,
                grouped: gridGrouped,
                symbolGrid: root.symbolGrid,
                nameGrid: root.nameGrid,
                barFirstRowCount: root.barFirstRowCount,
                minimumCellWidth: minCellWidth,
                numberSlotWidth: numberSlotWidth,
                gridTopRow: 0,
                reveal: reveal)

            root.gridItems = items
            root.gridSelectedIndex = selectedIndex
            root.selectedCategory = selectedCategory
            root.gridGrouped = gridGrouped
            host.rootView = root
            if let last = lastSignature {
                lastSignature = ContentSignature(
                    barItems: last.barItems, barSelectedIndex: last.barSelectedIndex,
                    barItemLimit: last.barItemLimit, gridItems: items,
                    gridSelectedIndex: selectedIndex, expanded: last.expanded,
                    selectedCategory: selectedCategory, gridGrouped: gridGrouped,
                    symbolGrid: last.symbolGrid, nameGrid: last.nameGrid,
                    barFirstRowCount: last.barFirstRowCount)
            }
        }

    private func updateViewport(final: Bool = false) {
        guard let panel, let container, let placement else { return }
        let glassFrame = placement.visibleFrame(reveal: reveal)
        let windowFrame = glassFrame.insetBy(dx: -Self.marginH, dy: -Self.marginV)
        let previousOrigin = panel.frame.origin
        let moved = panel.frame != windowFrame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 先改子视图尺寸再提交显示:确保玻璃节点按新尺寸+新内容绘制,避免旧全高内容被当缓存
        if moved { panel.setFrame(windowFrame, display: false) }
        container.applyViewport(size: glassFrame.size, fullHeight: placement.layout.fullHeight,
                                resting: motion == nil)
        if moved || final { panel.displayIfNeeded() }
        CATransaction.commit()
        if moved && panel.isVisible {
            if max(abs(windowFrame.origin.x - previousOrigin.x), abs(windowFrame.origin.y - previousOrigin.y)) > 20 {
                DebugLog.log("候选窗移动 (\(Int(previousOrigin.x)),\(Int(previousOrigin.y)))→(\(Int(windowFrame.origin.x)),\(Int(windowFrame.origin.y)))")
            }
            onFrameChange?(glassFrame)
        }
    }

    func shiftPanel(toOriginX originX: CGFloat) {
        guard let panel, var placement, let visible = panel.screen?.visibleFrame else { return }
        let left = originX + Self.marginH
        let inset = Self.screenInset + Self.marginH
        placement.left = min(max(left, visible.minX + inset), visible.maxX - placement.layout.width - inset)
        self.placement = placement
        updateViewport()
        InputController.dropletModel.applyPanelGeometry(originX: panel.frame.minX)
    }

    func hide() {
        lastSignature = nil
        lastCaret = .null
        anchorPinned = false
        pendingCaret = nil
        replacementAnchor = .null
        placement = nil
        stopAnimation()
        reveal = 0
        discardClippedGrid()
        selection.reset()
        disclosureMorph.reset()
        panel?.orderOut(nil)
        onFrameChange?(nil)
    }
}

private final class CandidatePanelContainer: NSView {
    private let glass = NSGlassEffectView()
    private let viewport = NSView()
    let host: NSHostingView<CandidateBarView>

    init(root: CandidateBarView) {
        host = NSHostingView(rootView: root)
        super.init(frame: .zero)
        wantsLayer = true
        autoresizesSubviews = false
        host.sizingOptions = []
        host.safeAreaRegions = []
        viewport.wantsLayer = true
        viewport.autoresizesSubviews = false
        viewport.layer?.masksToBounds = true
        viewport.layer?.cornerRadius = 15.5
        viewport.layer?.cornerCurve = .continuous
        viewport.addSubview(host)
        glass.cornerRadius = 15.5
        #if canImport(AppKit, _version: 2700)
        if #available(macOS 27.0, *) { glass.effectIsInteractive = false }
        #endif
        glass.contentView = viewport
        addSubview(glass)
    }

    required init?(coder: NSCoder) { nil }

    /// resting: 静止态(无动画进行)时 host 钉成可见高度,不在裁剪窗下留全高悬空层——
    /// 2026-12-23 真机录屏实锤:收起后 host 仍全高挂着旧展开内容,窗口服务端每次因
    /// 异步刷新重新合成时把这片旧像素甩上屏,表现为整块网格"幽灵"反复闪现。
    /// 动画中仍需全高钉顶(reveal 靠裁剪渐进露出),只有静止态收敛。
    func applyViewport(size: NSSize, fullHeight: CGFloat, resting: Bool) {
        let glassFrame = NSRect(origin: NSPoint(x: CandidateWindowController.marginH,
                                              y: CandidateWindowController.marginV), size: size)
        let viewportFrame = NSRect(origin: .zero, size: size)
        let hostHeight = resting ? min(fullHeight, size.height) : fullHeight
        let hostFrame = NSRect(x: 0, y: size.height - hostHeight,
                               width: size.width, height: hostHeight)
        if glass.frame != glassFrame { glass.frame = glassFrame }
        if viewport.frame != viewportFrame { viewport.frame = viewportFrame }
        if host.frame != hostFrame { host.frame = hostFrame }
    }

    func applyAppearance(_ appearance: NSAppearance) {
        glass.appearance = appearance
        viewport.appearance = appearance
        host.appearance = appearance
        glass.needsDisplay = true
        glass.layer?.setNeedsDisplay()
        host.needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance(effectiveAppearance)
    }
}
