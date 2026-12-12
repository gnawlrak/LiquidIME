import AppKit
import Carbon
import InputMethodKit
import IMECore
import RimeKit
import CRimeStd

struct ExtraSuggestion: Equatable {
    let display: String
    let commit: String
    let consumeSyllables: Int
}

/// 以 Squirrel 的 IMK 控制流为骨架：rimelibrime 负责全部输入法语义
/// （拼音、模糊音、整句、标点、翻页、强制上屏、用户词频），本类只做：
///   1. 事件 → Rime 键码（含 Shift 符号 / Caps / 修饰键释放）
///   2. Rime 上下文 → 宿主内联预编辑 + Liquid 候选窗
///   3. AFM3 候选重排（只改展示顺序，绝不改变当前焦点）
@objc(InputController)
final class InputController: IMKInputController {
    // MARK: - 共享 UI / 伴随面板状态

    static let dropletModel = CandidateDropletModel.shared
    private static var suffixSession: UInt = 0
    private static let suffixLock = NSLock()
    private static func ensureSuffixSession() -> UInt {
        if suffixSession == 0 {
            suffixSession = RimeEngine.shared.createSession()
        }
        return suffixSession
    }
    static weak var lastActive: InputController?
    private static weak var activeController: InputController? {
        willSet {
            if let previous = activeController, previous !== newValue {
                previous.cancelCandidateRequests()
            }
        }
    }

    private var ownsKeyboardInput: Bool { Self.activeController === self && client != nil }

    static let gridVisibleRows = 5
    static let gridMaxPages = 6

    // MARK: - Rime 会话状态

    private weak var client: IMKTextInput?
    private var session: UInt = 0
    private var currentApp = ""
    private var lastModifiers: NSEvent.ModifierFlags = []
    /// Rime 首次部署期间按下的键：全部吞掉排队，就绪后按顺序重放，避免首字漏进宿主
    private var pendingKeys: [(keycode: UInt32, modifiers: UInt32)] = []
    private var pendingTimer: Timer?
    private var preedit = ""
    private var lastPreedit = ""
    private var lastPage = -1
    private var composing = false
    private var asciiMode = false
    private var symbolMode = false
    private var symbolExpanded = false
    private var symbolBuffer = ""
    private var symbolSelection = 0
    private var symbolBarCount = 0
    private var symbolResults: [MathSymbolMatch] = []
    private var nameMode = false
    private var nameQuery = ""
    private var nameMatches: [GbrianNameMatch] = []
    private var nameSelection = 0
    private var nameGridExpanded = false
    private var namePeekMode = false
    private var namePeekPreedit = ""
    private var namePeekMatches: [GbrianNameMatch] = []
    private var namePeekSelection = 0
    private var namePeekTimer: DispatchWorkItem?

    private var snapshot: RimeSnapshot?
    private var displayed: [RimeKit.RimeCandidate] = []
    private var rimeHighlighted = 0
    private var rimePage = 0
    private var rimeLastPage = true

    struct BarCandidate {
        let text: String
        let rime: RimeEngine.FlatCandidate?
        var isAI: Bool
        let extra: ExtraSuggestion?

        private var learningText: String? { (extra?.consumeSyllables ?? 0) == 0 ? text : nil }

        static func arrange(_ items: [Self], for key: String, ranking: PersonalRanking,
                            keeping previous: Self?, defaultIndex: Int) -> (items: [Self], selected: Int) {
            let ordered = ranking.ordered(items, for: key) { $0.learningText }
            func position(of item: Self) -> Int? {
                ordered.firstIndex { $0.text == item.text && $0.extra == item.extra } ?? ordered.firstIndex { $0.text == item.text }
            }
            if let previous, let index = position(of: previous) { return (ordered, index) }
            if let text = ordered.first?.learningText, ranking.score(input: key, candidate: text) > 0 { return (ordered, 0) }
            if items.indices.contains(defaultIndex), let index = position(of: items[defaultIndex]) { return (ordered, index) }
            return (ordered, 0)
        }
    }
    private var barCandidates: [BarCandidate] = []
    private var barSelection = 0
    private var barSelectionManual = false
    private var mixedCandidates: [ExtraSuggestion] = []
    private var prefixCandidates: [ExtraSuggestion] = []
    private var poolPreedit = ""
    private var candidatePool: [RimeEngine.FlatCandidate] = []
    private var pageBoosts: [RimeEngine.FlatCandidate] = []
    private var suffixPreedit = ""
    private var suffixTask: Task<Void, Never>?
    private var extraCandidates: [ExtraSuggestion] {
        var seen = Set<String>()
        return Array((mixedCandidates + prefixCandidates)
            .filter { seen.insert($0.display).inserted }
            .prefix(6))
    }
    /// FM 重排：仅改变展示顺序，选中项按候选文字映射保持
    private var fmText: String?
    private var fmGeneration = 0
    private var fmTask: Task<Void, Never>?
    /// 已经为哪一段 preedit 发过 AFM 请求：防止结果回写 apply → 再请求的死循环
    private var fmRequestedPreedit = ""
    private var cloudTask: Task<Void, Never>?
    private var cloudSuggestion: String?
    private var cloudSuggestionPreedit = ""
    private var cloudGeneration = 0
    private var cloudRequestedPreedit = ""
    private var cloudCache: [String: String] = [:]
    private var lastMarkedText = ""
    private var lastMarkedCaret = -1
    private var lastMarkedSelStart = -1
    private var lastMarkedSelEnd = -1

    // MARK: - 展开网格

    private struct GridEntry {
        let text: String
        let page: Int
        let indexInPage: Int
        let strokes: Int?
        let radicalNumber: Int?
        let decomp: String?
        let radical: String?
        let isEmoji: Bool
        var commitText: String? = nil
        var extra: ExtraSuggestion? = nil
        var isAI: Bool = false
        var detail: String?
        var groupLabel: String? = nil
    }

    private var expanded = false
    private var gridRaw: [GridEntry] = []
    private var gridFlat: [GridEntry] = []
    private var gridSelected = 0
    private var gridSelectionTouched = false
    private var gridCategory: GridCategory = .frequency
    private var gridGrouped: Bool { gridCategory == .radical || gridCategory == .stroke }

    private var candidateWindow: CandidateWindowController { CandidateWindowController.shared }
    private var dropletModel: CandidateDropletModel { Self.dropletModel }

    // MARK: - 生命周期

    override init!(server: IMKServer!, delegate: Any!, client: Any!) {
        self.client = client as? IMKTextInput
        super.init(server: server, delegate: delegate, client: client)
        Self.lastActive = self
        dropletModel.onDrop = { [weak self] fraction in
            guard let self else { return }
            self.dropletModel.reset()
            guard !self.barCandidates.isEmpty else { return }
            let idx = max(0, min(self.barCandidates.count - 1, Int(fraction.rounded())))
            self.selectBar(idx)
        }
        dropletModel.onPanelShift = { originX in
            Self.lastActive?.candidateWindow.shiftPanel(toOriginX: originX)
        }
        RimeEngine.shared.prepare()
        GbrianSync.shared.start()
        DebugLog.log("Liquid 控制器初始化")
    }

    deinit {
        fmTask?.cancel()
        if session != 0 {
            RimeEngine.shared.destroySession(session)
        }
    }

    override func activateServer(_ sender: Any!) {
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode { endNameMode() }
        client = sender as? IMKTextInput
        Self.lastActive = self
        AccentStore.shared.update(bundleIdentifier: client?.bundleIdentifier())
        RimeEngine.shared.prepare()
        GbrianSync.shared.refreshNamesIfNeeded()
        GbrianSync.shared.pullHabitsIfNeeded()
        ensureSession()
        applyUserOptions()
        preedit = ""
        lastPreedit = ""
        // 与 Squirrel 相同：激活时用硬件状态校正 Caps，避免下一次 Caps 被误判为重复事件
        if CGEventSource.flagsState(.combinedSessionState).contains(.maskAlphaShift) {
            lastModifiers.insert(.capsLock)
        } else {
            lastModifiers.remove(.capsLock)
        }
        DebugLog.log("activateServer session=\(session) ready=\(RimeEngine.shared.isReady)")
    }

    override func deactivateServer(_ sender: Any!) {
        pendingKeys.removeAll()
        pendingTimer?.invalidate()
        pendingTimer = nil
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode { endNameMode() }
        if symbolMode { endSymbolMode() }
        if Self.activeController === self {
            Self.activeController = nil
            candidateWindow.hide()
        }
        commitComposition(sender)
        client = nil
    }

    override func hidePalettes() {
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode { endNameMode() }
        if Self.activeController === self || Self.activeController == nil {
            candidateWindow.hide()
        }
        super.hidePalettes()
    }

    override func commitComposition(_ sender: Any!) {
        if let sender = sender as? IMKTextInput {
            client = sender
        }
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode {
            endNameMode()
            return
        }
        if symbolMode {
            commitSymbol()
            return
        }
        guard session != 0, let input = RimeEngine.shared.getInput(session), !input.isEmpty else {
            clearMarkedText()
            resetComposition()
            return
        }
        insertText(input)
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "Liquid")
        let userDir = NSMenuItem(title: "打开用户目录", action: #selector(openUserDirectory(_:)), keyEquivalent: "")
        userDir.target = self
        menu.addItem(userDir)
        let logs = NSMenuItem(title: "打开日志目录", action: #selector(openLogs(_:)), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)
        menu.addItem(.separator())
        let learning = NSMenuItem(
            title: "学习记录：\(PersonalRanking.shared.entryCount) 条 · Rime 用户词库运行中",
            action: nil, keyEquivalent: "")
        learning.isEnabled = false
        menu.addItem(learning)
        let gbrain = NSMenuItem(
            title: "gbrain 人名：\(GbrianSync.shared.nameCount) 个 · 点击刷新",
            action: #selector(refreshGbrianNames(_:)), keyEquivalent: "")
        gbrain.target = self
        if GbrianSync.isEnabled { menu.addItem(gbrain) }
        let cloud = NSMenuItem(
            title: "云端模型设置…",
            action: #selector(openCloudSettings(_:)), keyEquivalent: "")
        cloud.target = self
        menu.addItem(cloud)
        let namePeekHint = NSMenuItem(
            title: "人名推荐：输入中按 ⌥N 预览，再按恢复",
            action: nil, keyEquivalent: "")
        namePeekHint.isEnabled = false
        if GbrianSync.isEnabled { menu.addItem(namePeekHint) }
        let nameHint = NSMenuItem(
            title: "人名输入：无输入时 ⌥N，Esc 退出",
            action: nil, keyEquivalent: "")
        nameHint.isEnabled = false
        menu.addItem(nameHint)
        return menu
    }

    @objc private func refreshGbrianNames(_ sender: Any?) {
        GbrianSync.shared.refreshNames(force: true)
    }

    @objc private func openCloudSettings(_ sender: Any?) {
        CloudSettingsWindowController.shared.show()
    }

    @objc func openUserDirectory(_ sender: Any?) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/LiquidIME/Rime", isDirectory: true)
        NSWorkspace.shared.open(url)
    }

    @objc func openLogs(_ sender: Any?) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/LiquidIME", isDirectory: true)
        NSWorkspace.shared.open(url)
    }

    // MARK: - 事件

    override func recognizedEvents(_ sender: Any!) -> Int {
        let events: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]
        return Int(events.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event, event.type == .keyDown || event.type == .flagsChanged,
              let inputClient = sender as? IMKTextInput else { return false }
        client = inputClient
        Self.activeController = self
        suffixTask?.cancel()
        cloudTask?.cancel()
        if event.type == .keyDown {
            DebugLog.log("rawKey kc=\(event.keyCode) chars='\(event.charactersIgnoringModifiers ?? "")' mods=\(event.modifierFlags.rawValue) preedit='\(preedit)' composing=\(composing) expanded=\(expanded) name=\(nameMode) peek=\(namePeekMode)")
        }
        let modifiers = event.modifierFlags
        if namePeekMode {
            if let handled = handleNamePeekKey(event) {
                return handled
            }
        }
        if nameMode {
            switch event.type {
            case .keyDown:
                return handleNameKey(event)
            case .flagsChanged:
                _ = handleFlagsChanged(event, modifiers: modifiers)
                renderNameCandidates()
                return true
            default:
                return true
            }
        }
        ensureSession()
        if session == 0 {
            if RimeEngine.shared.isReady {
                return false
            }
            return enqueuePending(event)
        }

        if let app = client?.bundleIdentifier(), currentApp != app {
            currentApp = app
            AccentStore.shared.update(bundleIdentifier: app)
            updateAppOptions()
        }

        if symbolMode {
            switch event.type {
            case .keyDown:
                return handleSymbolKey(event)
            case .flagsChanged:
                lastModifiers = modifiers
                return true
            default:
                return true
            }
        }

        switch event.type {
        case .flagsChanged:
            return handleFlagsChanged(event, modifiers: modifiers)
        case .keyDown:
            if modifiers.contains(.command) { return false }
            if GbrianSync.isEnabled, modifiers.contains(.option),
               event.keyCode == 45, !event.isARepeat {
                if composing, !preedit.isEmpty {
                    beginNamePeek()
                } else {
                    beginNameMode()
                }
                return true
            }
            if !expanded, !composing, preedit.isEmpty,
               isMathTrigger(event, modifiers: modifiers) {
                beginSymbolMode()
                return true
            }
            if expanded, handleGridKey(event) { return true }
            if handleLiquidNavigation(event, modifiers: modifiers) { return true }
            return handleRimeKey(event)
        default:
            return false
        }
    }

    private func handleFlagsChanged(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        let changes = lastModifiers.symmetricDifference(modifiers)
        if lastModifiers == modifiers {
            return true
        }

        var rimeModifiers = SquirrelKeycode.osxModifiersToRime(modifiers: modifiers)
        var keyCode = event.keyCode
        if !SquirrelKeycode.modifierKeycodes.contains(keyCode) {
            guard let inferred = SquirrelKeycode.inferModifierKeycode(from: changes) else {
                lastModifiers = modifiers
                refreshFromRime()
                return true
            }
            keyCode = inferred
        }
        let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(
            keycode: keyCode, keychar: nil, shift: false, caps: false)

        if changes.contains(.capsLock) {
            // Rime 期望在 lock mask 变化前看到 XK_Caps_Lock
            rimeModifiers ^= kLockMask.rawValue
            _ = processKey(rimeKeycode, modifiers: rimeModifiers)
        }

        // 先处理释放：部分修饰键释放在下一次 keyDown 才到
        var buffer: [(keycode: UInt32, modifier: UInt32)] = []
        for flag in [NSEvent.ModifierFlags.shift, .control, .option, .command] where changes.contains(flag) {
            if modifiers.contains(flag) {
                buffer.append((keycode: rimeKeycode, modifier: rimeModifiers))
            } else {
                buffer.insert((keycode: rimeKeycode, modifier: rimeModifiers | kReleaseMask.rawValue), at: 0)
            }
        }
        for (code, mask) in buffer {
            _ = processKey(code, modifiers: mask)
        }

        lastModifiers = modifiers
        refreshFromRime()
        return false
    }

    private func handleRimeKey(_ event: NSEvent) -> Bool {
        guard let mapped = rimeKey(for: event) else { return false }
        let handled = processKey(mapped.keycode, modifiers: mapped.modifiers)
        DebugLog.log("key kc=\(event.keyCode) handled=\(handled) preedit='\(preedit)'")
        return handled
    }

    // MARK: - 人名模式（⌥N）

    private func beginNameMode() {
        if namePeekMode { exitNamePeek(restore: false) }
        guard !nameMode else { return }
        pendingKeys.removeAll()
        pendingTimer?.invalidate()
        pendingTimer = nil
        if session != 0 { RimeEngine.shared.clear(session) }
        clearMarkedText()
        resetComposition()
        nameMode = true
        nameQuery = ""
        nameMatches = []
        nameSelection = 0
        nameGridExpanded = false
        AccentStore.shared.update(bundleIdentifier: client?.bundleIdentifier())
        GbrianSync.shared.refreshNamesIfNeeded()
        showNameMarkedText()
        renderNameCandidates()
        DebugLog.log("进入人名模式")
    }

    private func endNameMode() {
        guard nameMode else { return }
        nameMode = false
        nameQuery = ""
        nameMatches = []
        nameSelection = 0
        nameGridExpanded = false
        clearMarkedText()
        hideCandidates()
        DebugLog.log("退出人名模式")
    }

    private func handleNameKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
        if modifiers.contains(.command) || modifiers.contains(.control) { return false }
        let keyCode = Int(event.keyCode)
        if modifiers.contains(.option), keyCode == 45 {
            endNameMode()
            return true
        }
        if nameGridExpanded {
            switch keyCode {
            case 53:
                endNameMode()
                return true
            case 123:
                nameSelection = moveNameGrid(nameSelection, dx: -1, dy: 0, matches: nameMatches)
                renderNameCandidates()
                return true
            case 124:
                nameSelection = moveNameGrid(nameSelection, dx: 1, dy: 0, matches: nameMatches)
                renderNameCandidates()
                return true
            case 125:
                nameSelection = moveNameGrid(nameSelection, dx: 0, dy: 1, matches: nameMatches)
                renderNameCandidates()
                return true
            case 126:
                if isNameFirstRow(nameSelection, matches: nameMatches) {
                    nameGridExpanded = false
                    renderNameCandidates()
                } else {
                    nameSelection = moveNameGrid(nameSelection, dx: 0, dy: -1, matches: nameMatches)
                    renderNameCandidates()
                }
                return true
            case 51:
                nameGridExpanded = false
                if !nameQuery.isEmpty {
                    nameQuery.removeLast()
                    updateNameMatches()
                } else {
                    renderNameCandidates()
                }
                return true
            case 49, 36, 76:
                if nameMatches.indices.contains(nameSelection) {
                    selectName(nameSelection)
                }
                return true
            default:
                if let chars = event.characters, chars.count == 1,
                   let digit = Int(chars), digit >= 1, digit <= 9 {
                    if let index = nameIndexInCurrentRow(
                        digit - 1, selection: nameSelection, matches: nameMatches) {
                        selectName(index)
                    }
                    return true
                }
                if modifiers.intersection([.option, .command, .control]).isEmpty,
                   let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                    let allowed = chars.lowercased().filter {
                        $0.isASCII && ($0.isLetter || $0.isNumber)
                    }
                    if !allowed.isEmpty {
                        nameGridExpanded = false
                        nameQuery += allowed
                        if nameQuery.count > 32 { nameQuery = String(nameQuery.suffix(32)) }
                        updateNameMatches()
                    }
                    return true
                }
                return true
            }
        }
        switch keyCode {
        case 53:
            endNameMode()
            return true
        case 51:
            if !nameQuery.isEmpty {
                nameQuery.removeLast()
                updateNameMatches()
            }
            return true
        case 125:
            if !nameMatches.isEmpty {
                nameGridExpanded = true
                renderNameCandidates()
            }
            return true
        case 123, 126:
            if nameSelection > 0 {
                nameSelection -= 1
                renderNameCandidates()
            }
            return true
        case 124:
            let visible = visibleNameCount(nameMatches)
            if nameSelection + 1 < min(nameMatches.count, visible) {
                nameSelection += 1
                renderNameCandidates()
            }
            return true
        case 49, 36, 76:
            if nameMatches.indices.contains(nameSelection) {
                selectName(nameSelection)
            }
            return true
        default:
            if let chars = event.characters, chars.count == 1,
               let digit = Int(chars), digit >= 1, digit <= 9 {
                let index = digit - 1
                if index < visibleNameCount(nameMatches), nameMatches.indices.contains(index) {
                    selectName(index)
                }
                return true
            }
            if modifiers.intersection([.option, .command, .control]).isEmpty,
               let chars = event.charactersIgnoringModifiers, !chars.isEmpty {
                let allowed = chars.lowercased().filter {
                    $0.isASCII && ($0.isLetter || $0.isNumber)
                }
                if !allowed.isEmpty {
                    nameQuery += allowed
                    if nameQuery.count > 32 {
                        nameQuery = String(nameQuery.suffix(32))
                    }
                    updateNameMatches()
                }
                return true
            }
            return true
        }
    }

    private func updateNameMatches() {
        nameMatches = nameQuery.isEmpty ? [] : gbrainNameMatches(for: nameQuery, limit: 60)
        nameSelection = 0
        nameGridExpanded = false
        showNameMarkedText()
        renderNameCandidates()
        DebugLog.log("人名模式 query='\(nameQuery)' matches=\(nameMatches.count)")
    }

    private func selectName(_ index: Int) {
        guard nameMatches.indices.contains(index) else { return }
        let selected = nameMatches[index].display
        let input = PersonalRanking.inputKey(nameQuery)
        nameMode = false
        nameQuery = ""
        nameMatches = []
        nameSelection = 0
        nameGridExpanded = false
        clearMarkedText()
        insertText(selected)
        candidateWindow.hide()
        recordSelection(selected, input: input, explicit: true)
        resetComposition()
        DebugLog.log("人名上屏 '\(selected)' key='\(input)'")
    }

    private func renderNameCandidates() {
        guard nameMode, client != nil, !nameMatches.isEmpty else {
            candidateWindow.hide()
            return
        }
        let rows = nameGridExpanded ? nameGridRows(for: nameMatches) : []
        var rowOf = Array(repeating: -1, count: nameMatches.count)
        var columnOf = Array(repeating: -1, count: nameMatches.count)
        for (rowIndex, row) in rows.enumerated() {
            for (column, index) in row.enumerated() where rowOf.indices.contains(index) {
                rowOf[index] = rowIndex
                columnOf[index] = column
            }
        }
        let selectedRow = rows.firstIndex { $0.contains(nameSelection) } ?? 0
        let items = nameMatches.enumerated().map { index, match in
            CandidateItem(
                index: index, text: match.display, isAI: false,
                label: nameGridExpanded && rowOf[index] == selectedRow
                    ? columnOf[index] + 1 : nil)
        }
        candidateWindow.show(
            barItems: nameGridExpanded ? [] : items,
            barSelectedIndex: nameGridExpanded ? -1 : min(nameSelection, max(0, items.count - 1)),
            gridItems: nameGridExpanded ? items : [],
            gridSelectedIndex: nameGridExpanded ? nameSelection : -1,
            expanded: nameGridExpanded,
            droplet: dropletModel,
            caretRect: Self.caretRect(client),
            selectedCategory: .frequency,
            nameGrid: true,
            onSelectBar: { [weak self] position in self?.selectName(position) },
            onSelectGrid: { [weak self] position in self?.selectName(position) },
            onToggleExpand: { [weak self] in self?.toggleNameGrid() })
    }

    private func toggleNameGrid() {
        let matches = nameMode ? nameMatches : namePeekMatches
        guard nameMode || namePeekMode, !matches.isEmpty else { return }
        nameGridExpanded.toggle()
        if !nameGridExpanded {
            let visible = visibleNameCount(matches)
            let clamped = max(0, visible - 1)
            if nameMode {
                nameSelection = min(nameSelection, max(0, clamped))
                renderNameCandidates()
            } else {
                namePeekSelection = min(namePeekSelection, max(0, clamped))
                renderNamePeekCandidates()
            }
        } else if nameMode {
            renderNameCandidates()
        } else {
            renderNamePeekCandidates()
        }
    }

    private func visibleNameCount(_ matches: [GbrianNameMatch]) -> Int {
        let items = matches.enumerated().map { index, match in
            CandidateItem(index: index, text: match.display, isAI: false)
        }
        return CandidateBarMetrics.fittingCount(
            items, width: CandidatePanelLayout.preferredWidth,
            fontSize: UserPrefs.candidateFontSize, itemLimit: 8)
    }

    private func nameGridRows(for matches: [GbrianNameMatch]) -> [[Int]] {
        let layout = CandidatePanelLayout()
        let widths = matches.map {
            ($0.display as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: CGFloat(UserPrefs.candidateFontSize))
            ]).width
        }
        return CandidateFlowLayout.rows(
            textWidths: widths,
            contentWidth: layout.width - 2 * CandidatePanelLayout.insetH,
            maxPerRow: 6, minimumCellWidth: nil, numberSlotWidth: 8)
    }

    private func isNameFirstRow(
        _ selection: Int, matches: [GbrianNameMatch]
    ) -> Bool {
        let rows = nameGridRows(for: matches)
        return (rows.firstIndex { $0.contains(selection) } ?? 0) == 0
    }

    private func nameIndexInCurrentRow(
        _ column: Int, selection: Int, matches: [GbrianNameMatch]
    ) -> Int? {
        let rows = nameGridRows(for: matches)
        guard let rowIndex = rows.firstIndex(where: { $0.contains(selection) }),
              rows[rowIndex].indices.contains(column) else { return nil }
        return rows[rowIndex][column]
    }

    private func moveNameGrid(
        _ selection: Int, dx: Int, dy: Int, matches: [GbrianNameMatch]
    ) -> Int {
        let rows = nameGridRows(for: matches)
        guard !rows.isEmpty else { return selection }
        let row = rows.firstIndex { $0.contains(selection) } ?? 0
        let column = rows[row].firstIndex(of: selection) ?? 0
        if dx < 0 {
            if column > 0 { return rows[row][column - 1] }
            if row > 0, let last = rows[row - 1].last { return last }
            return selection
        }
        if dx > 0 {
            if column + 1 < rows[row].count { return rows[row][column + 1] }
            if row + 1 < rows.count, let first = rows[row + 1].first { return first }
            return selection
        }
        if dy != 0 {
            let targetRow = max(0, min(rows.count - 1, row + dy))
            let targetColumn = min(column, max(0, rows[targetRow].count - 1))
            return rows[targetRow][targetColumn]
        }
        return selection
    }

    private func showNameMarkedText() {
        guard let client else { return }
        let text = nameQuery.isEmpty ? "人名" : nameQuery
        guard text != lastMarkedText else { return }
        lastMarkedText = text
        lastMarkedCaret = text.utf16.count
        lastMarkedSelStart = 0
        lastMarkedSelEnd = 0
        let attr = NSMutableAttributedString(string: text)
        let whole = NSRange(location: 0, length: attr.length)
        if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: whole)
            as? [NSAttributedString.Key: Any] {
            attr.setAttributes(attrs, range: whole)
        } else {
            attr.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: NSColor.labelColor
            ], range: whole)
        }
        client.setMarkedText(
            attr,
            selectionRange: NSRange(location: attr.length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    // MARK: - 当前拼音上的人名推荐（⌥N 预览，再按恢复）

    private func beginNamePeek() {
        guard !namePeekMode, composing, !preedit.isEmpty else { return }
        namePeekMode = true
        namePeekPreedit = preedit
        namePeekMatches = gbrainNameMatches(for: preedit, limit: 60)
        namePeekSelection = 0
        nameGridExpanded = false
        namePeekTimer?.cancel()
        namePeekTimer = nil
        AccentStore.shared.update(bundleIdentifier: client?.bundleIdentifier())
        if namePeekMatches.isEmpty {
            renderNameNoSuggestion()
            scheduleNamePeekRestore()
        } else {
            renderNamePeekCandidates()
        }
        DebugLog.log("人名推荐 preedit='\(preedit)' matches=\(namePeekMatches.count)")
    }

    private func exitNamePeek(restore: Bool) {
        guard namePeekMode else { return }
        namePeekMode = false
        namePeekTimer?.cancel()
        namePeekTimer = nil
        namePeekPreedit = ""
        namePeekMatches = []
        namePeekSelection = 0
        nameGridExpanded = false
        if restore {
            if let snap = snapshot {
                apply(snap, allowFM: false)
            } else {
                refreshFromRime()
                if snapshot == nil { hideCandidates() }
            }
        }
        DebugLog.log("退出人名推荐 restore=\(restore)")
    }

    private func scheduleNamePeekRestore() {
        namePeekTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.namePeekMode, self.namePeekMatches.isEmpty else { return }
            self.exitNamePeek(restore: true)
        }
        namePeekTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// true = 已消费；false = 交给宿主；nil = 已退出预览，继续走普通输入。
    private func handleNamePeekKey(_ event: NSEvent) -> Bool? {
        let modifiers = event.modifierFlags
        if event.type == .flagsChanged {
            _ = handleFlagsChanged(event, modifiers: modifiers)
            if namePeekMode {
                if namePeekMatches.isEmpty {
                    renderNameNoSuggestion()
                } else {
                    renderNamePeekCandidates()
                }
            }
            return true
        }
        if modifiers.contains(.command) || modifiers.contains(.control) {
            exitNamePeek(restore: true)
            return false
        }
        let keyCode = Int(event.keyCode)
        if modifiers.contains(.option), keyCode == 45 {
            exitNamePeek(restore: true)
            return true
        }
        if keyCode == 53 {
            exitNamePeek(restore: true)
            return true
        }
        guard !namePeekMatches.isEmpty else {
            exitNamePeek(restore: true)
            return nil
        }
        if nameGridExpanded {
            switch keyCode {
            case 123:
                namePeekSelection = moveNameGrid(
                    namePeekSelection, dx: -1, dy: 0, matches: namePeekMatches)
                renderNamePeekCandidates()
                return true
            case 124:
                namePeekSelection = moveNameGrid(
                    namePeekSelection, dx: 1, dy: 0, matches: namePeekMatches)
                renderNamePeekCandidates()
                return true
            case 125:
                namePeekSelection = moveNameGrid(
                    namePeekSelection, dx: 0, dy: 1, matches: namePeekMatches)
                renderNamePeekCandidates()
                return true
            case 126:
                if isNameFirstRow(namePeekSelection, matches: namePeekMatches) {
                    nameGridExpanded = false
                    renderNamePeekCandidates()
                } else {
                    namePeekSelection = moveNameGrid(
                        namePeekSelection, dx: 0, dy: -1, matches: namePeekMatches)
                    renderNamePeekCandidates()
                }
                return true
            case 49, 36, 76:
                commitNamePeek(namePeekSelection)
                return true
            default:
                if let chars = event.characters, chars.count == 1,
                   let digit = Int(chars), digit >= 1, digit <= 9 {
                    if let index = nameIndexInCurrentRow(
                        digit - 1, selection: namePeekSelection, matches: namePeekMatches) {
                        commitNamePeek(index)
                    }
                    return true
                }
                exitNamePeek(restore: true)
                return nil
            }
        }
        switch keyCode {
        case 125:
            if !namePeekMatches.isEmpty {
                nameGridExpanded = true
                renderNamePeekCandidates()
            }
            return true
        case 123, 126:
            if namePeekSelection > 0 {
                namePeekSelection -= 1
                renderNamePeekCandidates()
            }
            return true
        case 124:
            let visible = visibleNameCount(namePeekMatches)
            if namePeekSelection + 1 < min(namePeekMatches.count, visible) {
                namePeekSelection += 1
                renderNamePeekCandidates()
            }
            return true
        case 49, 36, 76:
            commitNamePeek(namePeekSelection)
            return true
        default:
            if let chars = event.characters, chars.count == 1,
               let digit = Int(chars), digit >= 1, digit <= 9 {
                let index = digit - 1
                if index < visibleNameCount(namePeekMatches),
                   namePeekMatches.indices.contains(index) {
                    commitNamePeek(index)
                }
                return true
            }
            exitNamePeek(restore: true)
            return nil
        }
    }

    private func commitNamePeek(_ index: Int) {
        guard namePeekMode, namePeekMatches.indices.contains(index) else { return }
        let selected = namePeekMatches[index].display
        let input = PersonalRanking.inputKey(namePeekPreedit)
        namePeekMode = false
        namePeekTimer?.cancel()
        namePeekTimer = nil
        namePeekPreedit = ""
        namePeekMatches = []
        namePeekSelection = 0
        nameGridExpanded = false
        if session != 0 { RimeEngine.shared.clear(session) }
        clearMarkedText()
        insertText(selected)
        candidateWindow.hide()
        recordSelection(selected, input: input, explicit: true)
        resetComposition()
        DebugLog.log("人名推荐上屏 '\(selected)' key='\(input)'")
    }

    private func renderNamePeekCandidates() {
        guard namePeekMode, client != nil, !namePeekMatches.isEmpty else {
            candidateWindow.hide()
            return
        }
        let rows = nameGridExpanded ? nameGridRows(for: namePeekMatches) : []
        var rowOf = Array(repeating: -1, count: namePeekMatches.count)
        var columnOf = Array(repeating: -1, count: namePeekMatches.count)
        for (rowIndex, row) in rows.enumerated() {
            for (column, index) in row.enumerated() where rowOf.indices.contains(index) {
                rowOf[index] = rowIndex
                columnOf[index] = column
            }
        }
        let selectedRow = rows.firstIndex { $0.contains(namePeekSelection) } ?? 0
        let items = namePeekMatches.enumerated().map { index, match in
            CandidateItem(
                index: index, text: match.display, isAI: false,
                label: nameGridExpanded && rowOf[index] == selectedRow
                    ? columnOf[index] + 1 : nil)
        }
        candidateWindow.show(
            barItems: nameGridExpanded ? [] : items,
            barSelectedIndex: nameGridExpanded ? -1 : min(namePeekSelection, max(0, items.count - 1)),
            gridItems: nameGridExpanded ? items : [],
            gridSelectedIndex: nameGridExpanded ? namePeekSelection : -1,
            expanded: nameGridExpanded,
            droplet: dropletModel,
            caretRect: Self.caretRect(client),
            selectedCategory: .frequency,
            nameGrid: true,
            onSelectBar: { [weak self] position in self?.commitNamePeek(position) },
            onSelectGrid: { [weak self] position in self?.commitNamePeek(position) },
            onToggleExpand: { [weak self] in self?.toggleNameGrid() })
    }

    private func renderNameNoSuggestion() {
        guard namePeekMode, client != nil else {
            candidateWindow.hide()
            return
        }
        let item = CandidateItem(
            index: 0, text: "无推荐", isAI: false, isPlaceholder: true)
        candidateWindow.show(
            barItems: [item],
            barSelectedIndex: -1,
            gridItems: [],
            gridSelectedIndex: -1,
            expanded: false,
            droplet: dropletModel,
            caretRect: Self.caretRect(client),
            selectedCategory: .frequency,
            onSelectBar: { _ in },
            onSelectGrid: { _ in },
            onToggleExpand: {})
    }

    // MARK: - 数学符号模式（反斜杠触发）

    private func isMathTrigger(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard !modifiers.contains(.command), !modifiers.contains(.control),
              modifiers.contains(.option) else { return false }
        return event.keyCode == 42 // Option + backslash
    }

    private func beginSymbolMode() {
        symbolMode = true
        symbolExpanded = false
        symbolBuffer = ""
        symbolSelection = 0
        symbolBarCount = 0
        symbolResults = []
        updateSymbolCandidates()
    }

    private func expandSymbolGrid() {
        guard !symbolExpanded else { return }
        symbolExpanded = true
        updateSymbolCandidates()
    }

    private func collapseSymbolGrid() {
        guard symbolExpanded else { return }
        symbolExpanded = false
        updateSymbolCandidates()
    }

    private func symbolGridRows() -> [[Int]] {
        let font = NSFont.systemFont(ofSize: CGFloat(UserPrefs.candidateFontSize))
        let widths = symbolResults.map { match in
            (match.symbol as NSString).size(withAttributes: [.font: font]).width
        }
        return CandidateFlowLayout.rows(
            textWidths: widths,
            contentWidth: CandidatePanelLayout.preferredWidth
                - 2 * CandidatePanelLayout.insetH,
            maxPerRow: 10,
            minimumCellWidth: 28,
            numberSlotWidth: 12)
    }

    private func symbolGridPosition(in rows: [[Int]]) -> (row: Int, col: Int) {
        for (rowIndex, row) in rows.enumerated() {
            if let col = row.firstIndex(of: symbolSelection) {
                return (rowIndex, col)
            }
        }
        return (0, 0)
    }

    private func moveSymbolRow(by delta: Int) {
        let rows = symbolGridRows()
        let position = symbolGridPosition(in: rows)
        let target = position.row + delta
        if target < 0 {
            collapseSymbolGrid()
            return
        }
        guard rows.indices.contains(target) else { return }
        let row = rows[target]
        guard !row.isEmpty else { return }
        symbolSelection = row[min(position.col, row.count - 1)]
        updateSymbolCandidates()
    }

    private func handleSymbolKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags
        if modifiers.contains(.command) || modifiers.contains(.control) || modifiers.contains(.option) {
            return true
        }
        let keyCode = Int(event.keyCode)
        switch keyCode {
        case 53:
            if symbolExpanded {
                collapseSymbolGrid()
            } else {
                endSymbolMode()
            }
            return true
        case 51:
            if symbolBuffer.isEmpty {
                if symbolExpanded {
                    collapseSymbolGrid()
                } else {
                    endSymbolMode()
                }
            } else {
                symbolBuffer.removeLast()
                symbolSelection = 0
                updateSymbolCandidates()
            }
            return true
        case 36, 76, 49:
            commitSymbol()
            return true
        case 123:
            if symbolSelection > 0 {
                symbolSelection -= 1
                updateSymbolCandidates()
            }
            return true
        case 124:
            let limit = symbolExpanded ? symbolResults.count : symbolBarCount
            if symbolSelection + 1 < limit {
                symbolSelection += 1
                updateSymbolCandidates()
            }
            return true
        case 125:
            if symbolExpanded {
                moveSymbolRow(by: 1)
            } else {
                expandSymbolGrid()
            }
            return true
        case 126:
            if symbolExpanded {
                moveSymbolRow(by: -1)
            }
            return true
        default:
            if let chars = event.characters, chars.count == 1,
               let digit = Int(chars), digit >= 1, digit <= 9 {
                if symbolExpanded {
                    let rows = symbolGridRows()
                    let position = symbolGridPosition(in: rows)
                    if let row = rows.indices.contains(position.row) ? rows[position.row] : nil,
                       digit - 1 < row.count {
                        symbolSelection = row[digit - 1]
                        commitSymbol()
                    }
                } else if digit - 1 < symbolBarCount {
                    commitSymbol(digit - 1)
                }
                return true
            }
            guard let char = event.characters?.first, char.isASCII,
                  char.isLetter || "+-*/<>=!^_.:~|".contains(char),
                  symbolBuffer.count < 24 else { return true }
            symbolBuffer.append(char)
            symbolSelection = 0
            updateSymbolCandidates()
            return true
        }
    }

    private func updateSymbolCandidates() {
        let all = MathSymbols.matches(for: symbolBuffer, limit: 200)
        let baseItems = all.enumerated().map { index, match in
            CandidateItem(index: index, text: match.symbol, isAI: false)
        }
        let fit = max(1, CandidateBarMetrics.fittingCount(
            baseItems, width: CandidatePanelLayout.preferredWidth,
            fontSize: UserPrefs.candidateFontSize, itemLimit: 24,
            cellPadding: 5))
        symbolBarCount = min(all.count, fit)
        symbolResults = all
        let selectionLimit = symbolExpanded
            ? max(0, symbolResults.count - 1) : max(0, symbolBarCount - 1)
        symbolSelection = min(symbolSelection, selectionLimit)
        updateSymbolMarkedText()
        guard !symbolResults.isEmpty else {
            candidateWindow.hide()
            return
        }
        let rows = symbolExpanded ? symbolGridRows() : []
        let activeRow = symbolExpanded ? symbolGridPosition(in: rows).row : -1
        let allItems = all.enumerated().map { index, match in
            var label: Int? = nil
            if symbolExpanded, rows.indices.contains(activeRow),
               let column = rows[activeRow].firstIndex(of: index) {
                label = column + 1
            }
            return CandidateItem(index: index, text: match.symbol, isAI: false, label: label)
        }
        if symbolExpanded {
            candidateWindow.show(
                barItems: [],
                barSelectedIndex: -1,
                barItemLimit: 24,
                gridItems: allItems,
                gridSelectedIndex: symbolSelection,
                expanded: true,
                droplet: dropletModel,
                caretRect: Self.caretRect(client),
                symbolGrid: true,
                onSelectBar: { _ in },
                onSelectGrid: { [weak self] index in self?.commitSymbol(index) },
                onToggleExpand: { [weak self] in self?.collapseSymbolGrid() })
        } else {
            candidateWindow.show(
                barItems: Array(allItems.prefix(symbolBarCount)),
                barSelectedIndex: symbolSelection,
                barItemLimit: 24,
                gridItems: [],
                gridSelectedIndex: -1,
                expanded: false,
                droplet: dropletModel,
                caretRect: Self.caretRect(client),
                symbolGrid: true,
                onSelectBar: { [weak self] index in self?.commitSymbol(index) },
                onSelectGrid: { _ in },
                onToggleExpand: { [weak self] in self?.expandSymbolGrid() })
        }
    }

    private func updateSymbolMarkedText() {
        guard let client else { return }
        let text = "\\" + symbolBuffer
        if text == lastMarkedText { return }
        lastMarkedText = text
        lastMarkedCaret = text.utf16.count
        lastMarkedSelStart = text.utf16.count
        lastMarkedSelEnd = text.utf16.count

        let attr = NSMutableAttributedString(string: text)
        let whole = NSRange(location: 0, length: attr.length)
        if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: whole)
            as? [NSAttributedString.Key: Any] {
            attr.setAttributes(attrs, range: whole)
        } else {
            attr.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: NSColor.labelColor,
            ], range: whole)
        }
        client.setMarkedText(
            attr,
            selectionRange: NSRange(location: attr.length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func commitSymbol(_ index: Int? = nil) {
        if symbolResults.isEmpty {
            insertText("\\" + symbolBuffer)
            endSymbolMode()
            return
        }
        let target = index ?? symbolSelection
        guard symbolResults.indices.contains(target) else {
            endSymbolMode()
            return
        }
        insertText(symbolResults[target].symbol)
        endSymbolMode()
    }

    private func endSymbolMode() {
        symbolMode = false
        symbolExpanded = false
        symbolBuffer = ""
        symbolSelection = 0
        symbolBarCount = 0
        symbolResults = []
        clearMarkedText()
        hideCandidates()
    }

    private func rimeKey(for event: NSEvent) -> (keycode: UInt32, modifiers: UInt32)? {
        var keyChars = event.charactersIgnoringModifiers
        let modifiers = event.modifierFlags
        let capitalModifiers = modifiers.isSubset(of: [.shift, .capsLock])
        if let code = keyChars?.first,
           (capitalModifiers && !code.isLetter) || (!capitalModifiers && !code.isASCII) {
            keyChars = event.characters
        }
        guard let char = keyChars?.first else { return nil }
        let rimeKeycode = SquirrelKeycode.osxKeycodeToRime(
            keycode: event.keyCode, keychar: char,
            shift: modifiers.contains(.shift), caps: modifiers.contains(.capsLock))
        guard rimeKeycode != 0, rimeKeycode != UInt32(XK_VoidSymbol) else { return nil }
        return (rimeKeycode, SquirrelKeycode.osxModifiersToRime(modifiers: modifiers))
    }

    /// 首次部署（约 1-3s）期间的按键：不交给宿主，缓存到 Rime 就绪后重放。
    private func enqueuePending(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              !event.modifierFlags.contains(.command),
              let mapped = rimeKey(for: event) else {
            return false
        }
        if pendingKeys.count < 256 {
            pendingKeys.append(mapped)
        }
        DebugLog.log("Rime 未就绪，按键入队 kc=\(event.keyCode) 队列=\(pendingKeys.count)")
        guard pendingTimer == nil else { return true }
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            guard RimeEngine.shared.isReady else { return }
            timer.invalidate()
            self.pendingTimer = nil
            self.ensureSession()
            guard self.session != 0 else {
                self.pendingKeys.removeAll()
                return
            }
            let queued = self.pendingKeys
            self.pendingKeys.removeAll()
            DebugLog.log("Rime 就绪，重放 \(queued.count) 个按键")
            for (code, mask) in queued {
                _ = self.processKey(code, modifiers: mask)
            }
            self.refreshFromRime()
        }
        pendingTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    // MARK: - Liquid 键盘导航（候选条 / 网格）

    /// 返回 true = 已消费。空间只在我们确实有候选时接管。
    private func handleLiquidNavigation(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard composing, !barCandidates.isEmpty else { return false }
        let keyCode = Int(event.keyCode)

        // ⌥←/⌥→：在拼音串内移动光标
        if modifiers.contains(.option), keyCode == 123 || keyCode == 124 {
            _ = moveCaret(left: keyCode == 123)
            return true
        }

        switch keyCode {
        case 123: // ←
            let pos = selectedBarIndex()
            if pos > 0 {
                barSelection = pos - 1
                barSelectionManual = true
                renderBar()
                return true
            }
            _ = moveCaret(left: true)
            return true
        case 124: // →
            // 光标还在拼音串中间时，→ 先移动光标；到末尾后才移动候选选择
            if !caretIsAtEnd {
                _ = moveCaret(left: false)
                return true
            }
            let pos = selectedBarIndex()
            let visible = CandidateBarMetrics.fittingCount(
                barCandidateItems(), width: CandidatePanelLayout.preferredWidth,
                fontSize: UserPrefs.candidateFontSize)
            if pos + 1 < min(visible, barCandidates.count) {
                barSelection = pos + 1
                barSelectionManual = true
                renderBar()
                return true
            }
            expandGrid()
            return true
        case 125: // ↓
            expandGrid()
            return true
        case 126: // ↑
            return false
        case 49: // space
            selectBar(selectedBarIndex(), explicit: barSelectionManual)
            return true
        case 36, 76: // return / keypad enter
            commitRawInput()
            return true
        case 53: // escape
            cancelCurrentComposition()
            return true
        default:
            if let chars = event.characters, chars.count == 1, let digit = Int(chars),
               digit >= 1, digit <= 9 {
                let idx = digit - 1
                if idx < barCandidates.count {
                    selectBar(idx)
                    return true
                }
            }
            return false
        }
    }

    private func handleGridKey(_ event: NSEvent) -> Bool {
        guard expanded else { return false }
        let keyCode = Int(event.keyCode)
        let rows = gridRows()
        let position = gridPosition(of: gridSelected, in: rows)
        switch keyCode {
        case 123:
            if position.col > 0, let currentRow = row(rows, position.row) {
                gridSelected = currentRow[position.col - 1]
                gridSelectionTouched = true
                renderGrid()
            } else if position.row > 0, let prev = row(rows, position.row - 1)?.last {
                gridSelected = prev
                gridSelectionTouched = true
                renderGrid()
            }
            return true
        case 124:
            if let currentRow = row(rows, position.row), position.col + 1 < currentRow.count {
                gridSelected = currentRow[position.col + 1]
                gridSelectionTouched = true
                renderGrid()
            } else if let next = row(rows, position.row + 1)?.first {
                gridSelected = next
                gridSelectionTouched = true
                renderGrid()
            }
            return true
        case 125:
            if let nextRow = row(rows, position.row + 1) {
                gridSelected = nextRow[min(position.col, nextRow.count - 1)]
                gridSelectionTouched = true
                DebugLog.log("网格 ↓ selected=\(gridSelected) row=\(position.row + 1)")
                renderGrid()
            }
            return true
        case 126:
            if position.row > 0, let prevRow = row(rows, position.row - 1) {
                gridSelected = prevRow[min(position.col, prevRow.count - 1)]
                gridSelectionTouched = true
                DebugLog.log("网格 ↑ selected=\(gridSelected) row=\(position.row - 1)")
                renderGrid()
            } else {
                collapseGrid()
            }
            return true
        case 49:
            selectGrid(gridSelected, explicit: gridSelectionTouched)
            return true
        case 36, 76:
            commitRawInput()
            return true
        case 53:
            cancelCurrentComposition()
            return true
        default:
            if let chars = event.characters, chars.count == 1,
               let digit = Int(chars), digit >= 1,
               let currentRow = row(rows, position.row),
               digit <= currentRow.count {
                if digit - 1 < currentRow.count {
                    gridSelectionTouched = true
                    selectGrid(currentRow[digit - 1])
                    return true
                }
                return true
            }
            // 输入新字符：先收起网格，再交给 Rime
            collapseGrid()
            return false
        }
    }

    private func gridRows() -> [[Int]] {
        guard !gridFlat.isEmpty else { return [] }
        let contentWidth = CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH
        let widths = gridFlat.map { gridTextWidth($0.text) }
        guard gridGrouped else {
            return CandidateFlowLayout.rows(
                textWidths: widths, contentWidth: contentWidth, maxPerRow: 6)
        }
        var groups: [[Int]] = []
        var current: [Int] = []
        for i in gridFlat.indices {
            if gridFlat[i].groupLabel != nil, !current.isEmpty {
                groups.append(current)
                current = []
            }
            current.append(i)
        }
        if !current.isEmpty { groups.append(current) }
        var rows: [[Int]] = []
        for group in groups {
            let local = CandidateFlowLayout.rows(
                textWidths: group.map { widths[$0] },
                contentWidth: max(80, contentWidth - 54),
                maxPerRow: 5)
            rows.append(contentsOf: local.map { $0.map { group[$0] } })
        }
        return rows
    }

    private func gridTextWidth(_ text: String) -> CGFloat {
        (text as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(UserPrefs.candidateFontSize))
        ]).width
    }

    private func gridPosition(of index: Int, in rows: [[Int]]) -> (row: Int, col: Int) {
        for (r, row) in rows.enumerated() {
            if let c = row.firstIndex(of: index) { return (r, c) }
        }
        return (0, 0)
    }

    private func row(_ rows: [[Int]], _ index: Int) -> [Int]? {
        rows.indices.contains(index) ? rows[index] : nil
    }

    private func rebuildBarCandidates(keepingFocus: Bool = false) {
        let previous = barCandidates.indices.contains(barSelection)
            ? barCandidates[barSelection] : nil
        let partialCommits = Set(prefixCandidates.map(\.commit))
        let hideEmoji = isShortInput(preedit)
        let key = PersonalRanking.pendingPinyin(preedit)
        let ranking = PersonalRanking.shared
        let preferred = ranking.lastChoice(for: key)
        let rime = displayed.enumerated().compactMap { index, candidate -> BarCandidate? in
            guard !partialCommits.contains(candidate.text) else { return nil }
            guard candidate.text == preferred || !(hideEmoji && CharMetaStore.shared.isEmoji(candidate.text)) else { return nil }
            let source = RimeEngine.FlatCandidate(text: candidate.text, page: rimePage, indexInPage: index)
            return BarCandidate(text: candidate.text, rime: source,
                                isAI: UserPrefs.fmEnhance && candidate.text == fmText,
                                extra: nil)
        }
        var merged = rime
        var cloudCount = 0
        if let cloud = cloudSuggestion,
           cloudSuggestionPreedit == preedit,
           !cloud.isEmpty {
            if let index = merged.firstIndex(where: { $0.text == cloud }) {
                var item = merged.remove(at: index)
                item.isAI = true
                merged.insert(item, at: 0)
                cloudCount = 1
            } else if let source = candidatePool.first(where: { $0.text == cloud }), !partialCommits.contains(cloud) {
                merged.insert(BarCandidate(text: cloud, rime: source, isAI: true, extra: nil), at: 0)
                cloudCount = 1
            }
        }
        var boostCount = 0
        if !pageBoosts.isEmpty {
            let existing = Set(merged.map(\.text))
            let boosts = pageBoosts.compactMap { source -> BarCandidate? in
                guard !existing.contains(source.text), !partialCommits.contains(source.text) else { return nil }
                return BarCandidate(text: source.text, rime: source, isAI: false, extra: nil)
            }
            if !boosts.isEmpty {
                merged.insert(contentsOf: boosts, at: cloudCount)
                boostCount = boosts.count
            }
        }
        if !extraCandidates.isEmpty, !rime.isEmpty {
            let existing = Set(merged.map(\.text))
            let extras = extraCandidates.compactMap { suggestion -> BarCandidate? in
                guard !existing.contains(suggestion.display) else { return nil }
                return BarCandidate(text: suggestion.display, rime: nil,
                                    isAI: false, extra: suggestion)
            }
            merged.insert(contentsOf: extras,
                          at: min(1 + cloudCount + boostCount, merged.count))
        }
        if cloudSuggestion == nil, let fmText,
           let index = merged.firstIndex(where: { $0.text == fmText }) {
            var item = merged.remove(at: index)
            item.isAI = true
            merged.insert(item, at: 0)
        }
        let cloudMatchesBoost = cloudSuggestion.map { cloud in
            pageBoosts.contains { $0.text == cloud }
        } ?? false
        let defaultIndex: Int
        if cloudCount > 0 && cloudMatchesBoost {
            defaultIndex = 0
        } else if boostCount > 0 {
            defaultIndex = cloudCount
        } else {
            defaultIndex = merged.firstIndex(where: { $0.rime?.page == rimePage && $0.rime?.indexInPage == rimeHighlighted }) ?? 0
        }
        (barCandidates, barSelection) = BarCandidate.arrange(merged, for: key, ranking: ranking,
            keeping: barSelectionManual || keepingFocus ? previous : nil, defaultIndex: defaultIndex)
    }

    private func recordSelection(_ text: String, input: String, explicit: Bool) {
        guard !input.isEmpty else { return }
        PersonalRanking.shared.record(input: input, candidate: text, explicit: explicit)
        GbrianSync.shared.recordSelection(input: input, candidate: text)
    }

    private func gbrainNameMatches(for input: String, limit: Int = 4) -> [GbrianNameMatch] {
        let matches = GbrianSync.shared.nameMatches(for: input, limit: limit)
        let key = PersonalRanking.inputKey(input)
        guard !key.isEmpty, matches.count > 1 else { return matches }
        return matches.sorted { lhs, rhs in
            let ls = PersonalRanking.shared.score(input: key, candidate: lhs.display)
            let rs = PersonalRanking.shared.score(input: key, candidate: rhs.display)
            if ls != rs { return ls > rs }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.display.count < rhs.display.count
        }
    }

    private func isShortInput(_ preedit: String) -> Bool {
        guard Self.isPurePinyin(preedit) else { return false }
        let letters = preedit.filter { $0.isLetter }
        return letters.count >= 2 && letters.count <= 6
    }

    private static func isPurePinyin(_ preedit: String) -> Bool {
        !preedit.isEmpty && preedit.allSatisfy {
            $0.isASCII && ($0.isLetter || $0 == "'" || $0 == " ")
        }
    }

    private func refreshPageBoosts(_ snap: RimeSnapshot) {
        let key = PersonalRanking.pendingPinyin(snap.preedit)
        let preferred = PersonalRanking.shared.lastChoice(for: key)
        let pageTexts = Set(snap.candidates.map(\.text))
        let short = isShortInput(snap.preedit)
        let missingPreference = preferred.map { !pageTexts.contains($0) } ?? false
        guard snap.page == 0, !pageTexts.isEmpty, short || missingPreference else {
            pageBoosts = []
            return
        }
        if poolPreedit != snap.preedit {
            let (flat, _) = RimeEngine.shared.collectCandidates(session, maxPages: Self.gridMaxPages)
            var seen = Set<String>()
            candidatePool = flat.filter { !$0.text.isEmpty && seen.insert($0.text).inserted }
            poolPreedit = snap.preedit
        }
        pageBoosts = Self.boosts(from: candidatePool, outside: pageTexts, for: key, short: short, ranking: .shared)
    }

    static func boosts(from pool: [RimeEngine.FlatCandidate], outside pageTexts: Set<String>, for key: String,
                       short: Bool, ranking: PersonalRanking) -> [RimeEngine.FlatCandidate] {
        let preferred = ranking.lastChoice(for: key)
        var ranked: [(source: RimeEngine.FlatCandidate, score: Int)] = []
        for source in pool where !pageTexts.contains(source.text) {
            let text = source.text
            guard text == preferred || (short && !CharMetaStore.shared.isEmoji(text)) else { continue }
            let learned = ranking.score(input: key, candidate: text)
            let common = short ? CommonPhrases.rank(text) : 0
            guard learned > 0 || common > 0 else { continue }
            ranked.append((source, learned * 10_000 + common))
        }
        return ranked.sorted { $0.score > $1.score }.prefix(3).map(\.source)
    }

    private func scheduleCloudShortPrediction(_ snap: RimeSnapshot) {
        guard UserPrefs.fmEnhance, ModelPrefs.cloudEnabled,
              CloudProviderModel.configured() != nil else {
            cloudSuggestion = nil
            cloudSuggestionPreedit = ""
            return
        }
        guard composing, isShortInput(snap.preedit), snap.candidates.count > 1 else { return }
        let preeditSnapshot = snap.preedit
        guard cloudRequestedPreedit != preeditSnapshot else { return }
        cloudRequestedPreedit = preeditSnapshot
        cloudGeneration &+= 1
        let generation = cloudGeneration
        cloudTask?.cancel()

        let raw = snap.preedit.replacingOccurrences(of: " ", with: "")
        let context = Self.contextBeforeCaret(client)
        let cacheKey = raw + "\u{1F}" + ModelPrefs.cloudModel
            + "\u{1F}" + String(context.suffix(24))
        if let cached = cloudCache[cacheKey] {
            cloudSuggestion = cached
            cloudSuggestionPreedit = preeditSnapshot
            rebuildBarCandidates(keepingFocus: true)
            if expanded { rebuildGrid(selectingID: nil) } else { renderBar() }
            return
        }

        cloudTask = Task.detached(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let candidates = Self.collectCloudCandidates(raw: raw)
            guard !candidates.isEmpty, !Task.isCancelled else { return }
            let best = await FMReranker.shared.rerank(
                context: context, pinyin: raw, candidates: candidates,
                allowOnDeviceFallback: false)
            guard !Task.isCancelled,
                  let best, candidates.indices.contains(best) else { return }
            let chosen = candidates[best]
            guard !chosen.isEmpty, !CharMetaStore.shared.isEmoji(chosen) else { return }
            await MainActor.run { [weak self] in
                guard let self, self.ownsKeyboardInput, !Task.isCancelled,
                      self.cloudGeneration == generation,
                      self.lastPreedit == preeditSnapshot,
                      self.cloudRequestedPreedit == preeditSnapshot else { return }
                if self.cloudCache.count > 120 {
                    self.cloudCache.removeAll(keepingCapacity: true)
                }
                self.cloudCache[cacheKey] = chosen
                self.cloudSuggestion = chosen
                self.cloudSuggestionPreedit = preeditSnapshot
                self.rebuildBarCandidates(keepingFocus: true)
                if self.expanded {
                    self.rebuildGrid(selectingID: nil)
                } else {
                    self.renderBar()
                }
                DebugLog.log("cloud short → \(chosen) input='\(preeditSnapshot)'")
            }
        }
    }

    private static func collectCloudCandidates(raw: String) -> [String] {
        guard !Task.isCancelled else { return [] }
        let auxiliary = ensureSuffixSession()
        guard auxiliary != 0 else { return [] }
        suffixLock.lock()
        defer { suffixLock.unlock() }
        RimeEngine.shared.clear(auxiliary)
        for scalar in raw.unicodeScalars {
            guard !Task.isCancelled else { return [] }
            _ = RimeEngine.shared.step(
                auxiliary, keyCode: Int32(scalar.value), mask: 0)
        }
        let (flat, _) = RimeEngine.shared.collectCandidates(
            auxiliary, maxPages: 6)
        var seen = Set<String>()
        return Array(flat.map(\.text).filter {
            !$0.isEmpty && seen.insert($0).inserted
                && !CharMetaStore.shared.isEmoji($0)
        }.prefix(40))
    }

    private func selectedBarIndex() -> Int {
        return min(max(0, barSelection), max(0, barCandidates.count - 1))
    }

    // MARK: - Rime 调用

    private func ensureSession() {
        guard session == 0, RimeEngine.shared.isReady else { return }
        session = RimeEngine.shared.createSession()
        if session != 0 {
            applyUserOptions()
            DebugLog.log("Rime 会话建立 id=\(session)")
        }
    }

    private func applyUserOptions() {
        guard session != 0 else { return }
        let fullWidth = UserPrefs.fullWidthPunct
        RimeEngine.shared.setOption(session, "ascii_punct", !fullWidth)
    }

    private func updateAppOptions() {
        // rime-ice 的 app_options 由 Rime 配置自行处理；这里保留钩子。
    }

    private func processKey(_ keycode: UInt32, modifiers: UInt32) -> Bool {
        guard session != 0 else { return false }
        let step = RimeEngine.shared.step(session, keyCode: Int32(keycode), mask: Int32(modifiers))
        if let commit = step.commit, !commit.isEmpty {
            insertText(commit)
            clearMarkedText()
            resetComposition()
            return true
        }
        if let snap = step.snapshot {
            apply(snap)
        } else if step.handled {
            hideCandidates()
        }
        return step.handled
    }

    private func refreshFromRime() {
        guard session != 0, let snap = RimeEngine.shared.snapshot(session) else { return }
        apply(snap)
    }

    private func apply(_ snap: RimeSnapshot, allowFM: Bool = true) {
        guard ownsKeyboardInput else { return }
        guard !nameMode, !namePeekMode else { return }
        if snap.preedit != lastPreedit {
            expanded = false
            gridRaw.removeAll()
            gridFlat.removeAll()
            gridSelected = 0
            gridSelectionTouched = false
            gridCategory = .frequency
            barSelection = 0
            barSelectionManual = false
            mixedCandidates = []
            prefixCandidates = []
            poolPreedit = ""
            candidatePool = []
            pageBoosts = []
            cancelCandidateRequests()
            fmText = nil
            cloudSuggestion = nil
            cloudSuggestionPreedit = ""
            lastPreedit = snap.preedit
        }
        let pageChanged = snap.page != lastPage
        if pageChanged {
            barSelectionManual = false
            fmText = nil
            fmRequestedPreedit = ""
            lastPage = snap.page
        }
        snapshot = snap
        preedit = snap.preedit
        composing = snap.isComposing && !snap.preedit.isEmpty
        asciiMode = snap.isAsciiMode
        displayed = snap.candidates
        rimeHighlighted = snap.highlighted
        rimePage = snap.page
        rimeLastPage = snap.isLastPage
        refreshPageBoosts(snap)
        rebuildBarCandidates()
        scheduleExtraCandidates(snap)
        scheduleCloudShortPrediction(snap)
        if pageChanged && expanded {
            rebuildGrid(selectingID: nil)
        }

        if snap.isAsciiMode || (!snap.isComposing && snap.preedit.isEmpty) {
            clearMarkedText()
            hideCandidates()
            return
        }

        showMarkedText(snap)
        if expanded {
            renderGrid()
        } else if !displayed.isEmpty {
            renderBar()
            if allowFM {
                scheduleFMPrediction(snap)
            }
        } else {
            hideCandidates()
        }
    }

    // MARK: - 宿主内联预编辑

    private func showMarkedText(_ snap: RimeSnapshot) {
        guard let client else { return }
        guard !snap.preedit.isEmpty else {
            clearMarkedText()
            return
        }
        let selStart = Self.utf16Offset(utf8Offset: snap.selectionStart, in: snap.preedit)
        let selEnd = Self.utf16Offset(utf8Offset: snap.selectionEnd, in: snap.preedit)
        let caret = Self.utf16Offset(utf8Offset: snap.cursorPosition, in: snap.preedit)
        // 候选列表刷新（尤其 AFM 异步结果）不应重复 setMarkedText：重复调用会让宿主
        // 重算 marked range，表现为光标/候选位置抖动，甚至把输入框滚一下。
        if snap.preedit == lastMarkedText, caret == lastMarkedCaret,
           selStart == lastMarkedSelStart, selEnd == lastMarkedSelEnd {
            return
        }
        lastMarkedText = snap.preedit
        lastMarkedCaret = caret
        lastMarkedSelStart = selStart
        lastMarkedSelEnd = selEnd

        let attr = NSMutableAttributedString(string: snap.preedit)
        let whole = NSRange(location: 0, length: attr.length)

        if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: whole) as? [NSAttributedString.Key: Any] {
            attr.setAttributes(attrs, range: whole)
        } else {
            attr.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: NSColor.labelColor
            ], range: whole)
        }

        if selStart > 0 {
            if let attrs = mark(forStyle: kTSMHiliteConvertedText, at: NSRange(location: 0, length: selStart)) as? [NSAttributedString.Key: Any] {
                attr.setAttributes(attrs, range: NSRange(location: 0, length: selStart))
            }
        }
        if selEnd > selStart {
            if let attrs = mark(forStyle: kTSMHiliteSelectedRawText, at: NSRange(location: selStart, length: selEnd - selStart)) as? [NSAttributedString.Key: Any] {
                attr.setAttributes(attrs, range: NSRange(location: selStart, length: selEnd - selStart))
            }
        }

        client.setMarkedText(
            attr,
            selectionRange: NSRange(location: min(caret, attr.length), length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func clearMarkedText() {
        lastMarkedText = ""
        lastMarkedCaret = -1
        lastMarkedSelStart = -1
        lastMarkedSelEnd = -1
        client?.setMarkedText(
            NSAttributedString(),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private static func utf16Offset(utf8Offset: Int, in text: String) -> Int {
        guard utf8Offset > 0 else { return 0 }
        let utf8 = text.utf8
        let clamped = min(utf8Offset, utf8.count)
        guard let idx = utf8.index(utf8.startIndex, offsetBy: clamped, limitedBy: utf8.endIndex),
              let stringIndex = String.Index(idx, within: text) else {
            return text.utf16.count
        }
        return stringIndex.utf16Offset(in: text)
    }

    // MARK: - 候选窗

    private func renderBar() {
        guard !nameMode, !namePeekMode else { return }
        guard let snap = snapshot, !displayed.isEmpty else {
            hideCandidates()
            return
        }
        let barItems = barCandidateItems()
        let selected = selectedBarIndex()
        let caret = Self.caretRect(client)
        candidateWindow.show(
            barItems: barItems,
            barSelectedIndex: min(selected, max(0, barItems.count - 1)),
            gridItems: [],
            gridSelectedIndex: -1,
            expanded: false,
            droplet: dropletModel,
            caretRect: caret,
            selectedCategory: gridCategory,
            gridGrouped: gridGrouped,
            onSelectCategory: { [weak self] category in
                self?.selectGridCategory(category)
            },
            onSelectBar: { [weak self] position in
                self?.selectBar(position)
            },
            onSelectGrid: { [weak self] i in
                self?.selectGrid(i)
            },
            onToggleExpand: { [weak self] in
                self?.expandGrid()
            })
        DebugLog.log("候选条 preedit='\(snap.preedit)' \(barItems.map { $0.text }.joined(separator: "|")) sel=\(selected)")
    }

    private func renderGrid() {
        guard expanded, !nameMode, !namePeekMode else { return }
        let position = gridPosition(of: gridSelected, in: gridRows())
        let items = gridCandidateItems(activeRow: position.row)
        let caret = Self.caretRect(client)
        candidateWindow.show(
            barItems: [],
            barSelectedIndex: -1,
            gridItems: items,
            gridSelectedIndex: gridSelected,
            expanded: true,
            droplet: dropletModel,
            caretRect: caret,
            selectedCategory: gridCategory,
            gridGrouped: gridGrouped,
            onSelectCategory: { [weak self] category in
                self?.selectGridCategory(category)
            },
            onSelectBar: { [weak self] position in
                self?.selectGrid(position)
            },
            onSelectGrid: { [weak self] i in
                self?.selectGrid(i)
            },
            onToggleExpand: { [weak self] in
                self?.collapseGrid()
            })
    }

    private func barCandidateItems() -> [CandidateItem] {
        barCandidates.enumerated().map { position, candidate in
            CandidateItem(index: position, text: candidate.text,
                          isAI: candidate.isAI)
        }
    }

    private func gridCandidateItems(activeRow: Int = -1) -> [CandidateItem] {
        let rows = gridRows()
        var rowOf = Array(repeating: -1, count: gridFlat.count)
        var columnOf = Array(repeating: -1, count: gridFlat.count)
        for (r, row) in rows.enumerated() {
            for (c, index) in row.enumerated() where rowOf.indices.contains(index) {
                rowOf[index] = r
                columnOf[index] = c
            }
        }
        return gridFlat.enumerated().map { i, c in
            return CandidateItem(
                index: i, text: c.text,
                isAI: c.isAI || (UserPrefs.fmEnhance && c.text == fmText),
                label: (gridGrouped || activeRow < 0) ? nil
                    : (rowOf[i] == activeRow ? columnOf[i] + 1 : nil),
                detail: c.detail,
                groupLabel: c.groupLabel)
        }
    }

    private func hideCandidates() {
        guard Self.activeController === self else { return }
        candidateWindow.hide()
    }

    private func cancelCandidateRequests() {
        suffixTask?.cancel()
        suffixPreedit = ""
        fmTask?.cancel()
        fmGeneration &+= 1
        fmRequestedPreedit = ""
        cloudTask?.cancel()
        cloudGeneration &+= 1
        cloudRequestedPreedit = ""
    }

    private func expandGrid() {
        guard session != 0, !displayed.isEmpty else { return }
        let (flat, currentPage) = RimeEngine.shared.collectCandidates(session, maxPages: Self.gridMaxPages)
        guard !flat.isEmpty else { return }
        let store = CharMetaStore.shared
        gridRaw = flat.map { c in
            let meta = store.meta(for: c.text)
            return GridEntry(
                text: c.text, page: c.page, indexInPage: c.indexInPage,
                strokes: meta?.strokes, radicalNumber: meta?.radicalNumber,
                decomp: meta?.decomp, radical: meta?.radical,
                isEmoji: store.isEmoji(c.text), detail: nil)
        }
        let selected = barCandidates.indices.contains(selectedBarIndex()) ? barCandidates[selectedBarIndex()] : nil
        let targetID = selected.map { item in
            item.rime.map { "\($0.page):\($0.indexInPage)" } ?? "suffix:\(item.text)"
        }
        gridSelectionTouched = barSelectionManual
        gridSelected = 0
        expanded = true
        rebuildGrid(selectingID: targetID)
        DebugLog.log("展开网格 raw=\(gridRaw.count) category=\(gridCategory.rawValue) shown=\(gridFlat.count) selected=\(gridSelected) currentPage=\(currentPage)")
    }

    private func collapseGrid() {
        guard expanded else { return }
        expanded = false
        gridSelectionTouched = false
        gridSelected = 0
        refreshFromRime()
        renderBar()
    }

    private func selectGrid(_ index: Int, explicit: Bool = true) {
        guard index >= 0, index < gridFlat.count else { return }
        let candidate = gridFlat[index]
        if let extra = candidate.extra {
            commitExtraSuggestion(extra, explicit: explicit)
        } else {
            selectRimeCandidate(.init(text: candidate.text, page: candidate.page, indexInPage: candidate.indexInPage), explicit: explicit)
        }
    }

    private func currentPageForSelection() -> Int {
        // collectCandidates 结束时会恢复到展开前的页
        snapshot?.page ?? rimePage
    }

    private func gridID(_ entry: GridEntry) -> String {
        if let text = entry.commitText { return "suffix:\(text)" }
        return "\(entry.page):\(entry.indexInPage)"
    }

    private func currentExpandedEntry() -> GridEntry? {
        gridFlat.indices.contains(gridSelected) ? gridFlat[gridSelected] : nil
    }

    private func selectGridCategory(_ category: GridCategory) {
        guard expanded, gridCategory != category else { return }
        let currentID = currentExpandedEntry().map(gridID)
        gridCategory = category
        rebuildGrid(selectingID: currentID)
        DebugLog.log("网格分类 → \(category.title) shown=\(gridFlat.count)")
    }

    private func rebuildGrid(selectingID: String? = nil) {
        let targetID = selectingID ?? currentExpandedEntry().map(gridID)
        var entries = gridRaw
        switch gridCategory {
        case .frequency:
            break
        case .radical:
            var order: [String] = []
            var groups: [String: [GridEntry]] = [:]
            for entry in entries {
                let label = CharMetaStore.shared.radicalGlyph(number: entry.radicalNumber)
                    ?? CharMetaStore.shared.radicalLabel(entry.radical)
                guard let label else { continue }
                if groups[label] == nil { order.append(label) }
                groups[label, default: []].append(entry)
            }
            var grouped: [GridEntry] = []
            for label in order {
                for (i, var entry) in (groups[label] ?? []).enumerated() {
                    entry.groupLabel = i == 0 ? label : nil
                    entry.detail = nil
                    grouped.append(entry)
                }
            }
            entries = grouped
        case .stroke:
            var groups: [Int: [GridEntry]] = [:]
            var keys: [Int] = []
            for entry in entries {
                guard let strokes = entry.strokes else { continue }
                if groups[strokes] == nil { keys.append(strokes) }
                groups[strokes, default: []].append(entry)
            }
            keys.sort()
            var grouped: [GridEntry] = []
            for strokes in keys {
                for (i, var entry) in (groups[strokes] ?? []).enumerated() {
                    entry.groupLabel = i == 0 ? "\(strokes)画" : nil
                    entry.detail = nil
                    grouped.append(entry)
                }
            }
            entries = grouped
        case .emoji:
            entries = entries.filter(\.isEmoji)
        case .decompose:
            entries = entries.filter { $0.decomp != nil }
        }
        for i in entries.indices {
            switch gridCategory {
            case .frequency, .emoji, .radical, .stroke:
                entries[i].detail = nil
            case .decompose:
                entries[i].detail = CharMetaStore.shared.decompLabel(entries[i].decomp)
            }
        }
        if gridCategory == .frequency {
            let partialCommits = Set(prefixCandidates.map(\.commit))
            if !partialCommits.isEmpty {
                entries.removeAll { $0.commitText == nil && partialCommits.contains($0.text) }
            }
        }
        if gridCategory == .frequency,
           let cloud = cloudSuggestion,
           cloudSuggestionPreedit == preedit,
           !cloud.isEmpty {
            if let index = entries.firstIndex(where: { $0.text == cloud }) {
                var item = entries.remove(at: index)
                item.isAI = true
                entries.insert(item, at: 0)
            }
        }
        if gridCategory == .frequency {
            var existing = Set(entries.map(\.text))
            var inserts: [GridEntry] = []
            for extra in extraCandidates where !existing.contains(extra.display) {
                existing.insert(extra.display)
                inserts.append(GridEntry(
                    text: extra.display, page: -1, indexInPage: inserts.count,
                    strokes: nil, radicalNumber: nil, decomp: nil, radical: nil,
                    isEmoji: false, commitText: extra.commit, extra: extra))
            }
            if !inserts.isEmpty {
                entries.insert(contentsOf: inserts, at: min(1, entries.count))
            }
            entries = PersonalRanking.shared.ordered(entries, for: PersonalRanking.pendingPinyin(preedit)) {
                ($0.extra?.consumeSyllables ?? 0) == 0 ? $0.text : nil
            }
        }
        gridFlat = entries
        if let targetID, let pos = entries.firstIndex(where: { gridID($0) == targetID }) {
            gridSelected = pos
        } else {
            gridSelected = min(gridSelected, max(0, entries.count - 1))
        }
        renderGrid()
    }

    private func selectBar(_ position: Int, explicit: Bool = true) {
        guard barCandidates.indices.contains(position) else { return }
        let candidate = barCandidates[position]
        if let source = candidate.rime {
            selectRimeCandidate(source, explicit: explicit)
        } else if let extra = candidate.extra {
            commitExtraSuggestion(extra, explicit: explicit)
        }
    }

    private func commitExtraSuggestion(_ suggestion: ExtraSuggestion, explicit: Bool) {
        let syllables = preedit.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let consume = suggestion.consumeSyllables
        if consume == 0 {
            recordSelection(suggestion.commit, input: PersonalRanking.pendingPinyin(preedit), explicit: explicit)
            insertText(suggestion.commit)
            if session != 0 { RimeEngine.shared.clear(session) }
            clearMarkedText()
            resetComposition()
            return
        }
        guard consume > 0, consume < syllables.count, session != 0, caretIsAtEnd else { return }
        let remaining = syllables.dropFirst(consume).joined()
        recordSelection(suggestion.commit, input: PersonalRanking.consumedInput(before: preedit, remaining: remaining), explicit: explicit)
        RimeEngine.shared.clear(session)
        clearMarkedText()
        insertText(suggestion.commit)
        var lastSnapshot: RimeSnapshot?
        for scalar in remaining.unicodeScalars {
            let step = RimeEngine.shared.step(
                session, keyCode: Int32(scalar.value), mask: 0)
            if let snapshot = step.snapshot {
                lastSnapshot = snapshot
            }
        }
        if let snapshot = lastSnapshot {
            apply(snapshot, allowFM: false)
        } else {
            resetComposition()
        }
        DebugLog.log("前缀上屏 '\(suggestion.commit)' consume=\(consume)/\(syllables.count) remain='\(remaining)'")
    }

    private func selectRimeCandidate(_ source: RimeEngine.FlatCandidate, explicit: Bool) {
        let step = RimeEngine.shared.selectAt(session, page: source.page, indexInPage: source.indexInPage,
                                              currentPage: currentPageForSelection(), expectedText: source.text)
        guard step.handled else {
            refreshFromRime()
            return
        }
        let remaining = step.snapshot?.preedit ?? ""
        let input = PersonalRanking.consumedInput(before: preedit, remaining: remaining)
        recordSelection(source.text, input: input, explicit: explicit)
        if let commit = step.commit, !commit.isEmpty {
            insertText(commit)
            clearMarkedText()
            resetComposition()
            return
        }
        expanded = false
        if let snap = step.snapshot {
            apply(snap)
        } else {
            refreshFromRime()
        }
    }

    private func commitRawInput() {
        guard session != 0 else { return }
        let raw = RimeEngine.shared.getInput(session) ?? preedit
        if !raw.isEmpty {
            insertText(raw)
        }
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    private func cancelCurrentComposition() {
        guard session != 0 else { return }
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    private func resetComposition() {
        if namePeekMode { exitNamePeek(restore: false) }
        nameGridExpanded = false
        namePeekTimer?.cancel()
        namePeekTimer = nil
        namePeekPreedit = ""
        namePeekMatches = []
        namePeekSelection = 0
        preedit = ""
        lastPreedit = ""
        composing = false
        displayed = []
        snapshot = nil
        expanded = false
        gridRaw = []
        gridFlat = []
        gridSelected = 0
        gridSelectionTouched = false
        gridCategory = .frequency
        barCandidates = []
        barSelection = 0
        barSelectionManual = false
        mixedCandidates = []
        prefixCandidates = []
        poolPreedit = ""
        candidatePool = []
        pageBoosts = []
        cancelCandidateRequests()
        fmText = nil
        cloudSuggestion = nil
        cloudSuggestionPreedit = ""
        dropletModel.reset()
        hideCandidates()
    }

    // MARK: - 光标移动（Option+←/→）

    private var caretIsAtEnd: Bool {
        guard let snapshot else { return true }
        return snapshot.cursorPosition >= snapshot.preedit.utf8.count
    }

    private func moveCaret(left: Bool) -> Bool {
        guard session != 0 else { return false }
        let current = RimeEngine.shared.getCaretPosition(session)
        var next = current
        if left {
            guard current > 0 else { return false }
            next = current - 1
        } else {
            let length = (RimeEngine.shared.getInput(session) ?? "").utf8.count
            guard current < length else { return false }
            next = current + 1
        }
        RimeEngine.shared.setCaretPosition(session, next)
        DebugLog.log("光标 \(current) → \(next)（\(left ? "左" : "右")）")
        refreshFromRime()
        return true
    }

    // MARK: - AFM3 重排（只提示，不抢焦点）

    private func scheduleExtraCandidates(_ snap: RimeSnapshot) {
        guard Self.isPurePinyin(snap.preedit) else {
            mixedCandidates = []
            prefixCandidates = []
            return
        }
        guard composing, !snap.candidates.isEmpty else { return }
        guard snap.cursorPosition >= snap.preedit.utf8.count else { return }
        let syllables = snap.preedit.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let raw = snap.preedit.replacingOccurrences(of: " ", with: "")
        let learnedPrefixes = PersonalRanking.shared.prefixChoices(for: syllables)
        guard syllables.count >= 4 || raw.count >= 4 || !learnedPrefixes.isEmpty else { return }
        let preeditSnapshot = snap.preedit
        guard suffixPreedit != preeditSnapshot else { return }
        suffixPreedit = preeditSnapshot
        suffixTask?.cancel()
        let existing = Set(snap.candidates.map(\.text))
        let full = snap.candidates.first?.text ?? ""
        let auxiliary = Self.ensureSuffixSession()
        guard auxiliary != 0 else { return }
        suffixTask = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: learnedPrefixes.isEmpty ? 300_000_000 : 120_000_000)
            guard !Task.isCancelled else { return }
            DebugLog.log("suffix lookup start")
            let startedAt = Date()
            let mixed = Self.lookupMixedCandidates(
                session: auxiliary, raw: raw, existing: existing, full: full
            ).map {
                ExtraSuggestion(display: $0, commit: $0, consumeSyllables: 0)
            }
            let prefixes = mixed.isEmpty || !learnedPrefixes.isEmpty
                ? Self.lookupPrefixCandidates(
                    session: auxiliary, syllables: syllables, existing: existing, full: full,
                    learned: learnedPrefixes, includeUnlearned: mixed.isEmpty)
                : []
            let elapsed = String(format: "%.0f", -startedAt.timeIntervalSinceNow * 1000)
            DebugLog.log("extra lookup done \(elapsed)ms mixed=\(mixed.count) prefixes=\(prefixes.count) canceled=\(Task.isCancelled)")
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.ownsKeyboardInput, !Task.isCancelled,
                      self.lastPreedit == preeditSnapshot else { return }
                self.mixedCandidates = mixed
                self.prefixCandidates = prefixes
                guard !self.namePeekMode, !self.nameMode else { return }
                self.rebuildBarCandidates(keepingFocus: true)
                if self.expanded {
                    self.rebuildGrid(selectingID: nil)
                } else {
                    self.renderBar()
                }
            }
        }
    }

    /// 长拼音停手后，从前往后用 1-5 个音节查短语。
    /// 选中前缀短语时只提交这段，剩余拼音继续留在组合里。
    static func lookupPrefixCandidates(
        session: UInt, syllables: [String], existing: Set<String>, full: String,
        learned: [Int: String] = [:], includeUnlearned: Bool = true
    ) -> [ExtraSuggestion] {
        guard session != 0, !Task.isCancelled else { return [] }
        suffixLock.lock()
        defer { suffixLock.unlock() }
        guard syllables.count >= 3 || !learned.isEmpty else { return [] }
        let longest = min(5, syllables.count - 1)
        guard longest >= 1 else { return [] }
        var queryBudget = 8

        func query(_ length: Int) -> [String] {
            guard !Task.isCancelled, queryBudget > 0 else { return [] }
            queryBudget -= 1
            let prefix = syllables.prefix(length).joined()
            RimeEngine.shared.clear(session)
            for scalar in prefix.unicodeScalars {
                guard !Task.isCancelled else { return [] }
                _ = RimeEngine.shared.step(
                    session, keyCode: Int32(scalar.value), mask: 0)
            }
            var list = RimeEngine.shared.snapshot(session)?.candidates.map(\.text) ?? []
            if let choice = learned[length], !list.contains(choice) {
                list = RimeEngine.shared.collectCandidates(session, maxPages: gridMaxPages).0.map(\.text)
            }
            DebugLog.log("prefix lookup len=\(length) pinyin='\(prefix)' list=\(list.prefix(5).joined(separator: "|"))")
            return list
        }

        var found: [ExtraSuggestion] = []
        let ordinaryLengths = includeUnlearned ? (1...longest).reversed().filter { learned[$0] == nil } : []
        for length in learned.keys.sorted(by: >) + ordinaryLengths {
            guard !Task.isCancelled, queryBudget > 0 else { break }
            guard length > 0, length < syllables.count else { continue }
            let candidates = query(length)
            let choice = learned[length].flatMap { candidates.contains($0) ? $0 : nil }
            guard let text = choice ?? candidates.first, !text.isEmpty, text != full,
                  !CharMetaStore.shared.isEmoji(text) else { continue }
            let standalonePhrase = length >= 2 && text.count == length && text.unicodeScalars.allSatisfy(\.properties.isIdeographic)
            let leadingCharacter = length == 1 && text.count == 1 && full.hasPrefix(text)
            guard choice != nil || (includeUnlearned && (standalonePhrase || leadingCharacter)) else { continue }
            let suggestion = ExtraSuggestion(
                display: text, commit: text, consumeSyllables: length)
            if let existing = found.firstIndex(where: { $0.commit == suggestion.commit }) {
                if length < found[existing].consumeSyllables {
                    found[existing] = suggestion
                }
            } else {
                found.append(suggestion)
            }
            if found.count >= 4 { break }
        }
        return found
    }

    /// 中英混打：在原始按键串里找英文后缀或英文前缀，与另一侧的中文候选合成。
    static func lookupMixedCandidates(
        session: UInt, raw: String, existing: Set<String>, full: String
    ) -> [String] {
        guard session != 0, !Task.isCancelled else { return [] }
        let letters = String(raw.lowercased().filter { $0.isASCII && $0.isLetter })
        guard letters.count >= 4, letters.count <= 28 else { return [] }
        suffixLock.lock()
        defer { suffixLock.unlock() }

        var cache: [String: [String]] = [:]
        var queryBudget = 10
        func query(_ fragment: String) -> [String] {
            if let hit = cache[fragment] { return hit }
            guard !Task.isCancelled, queryBudget > 0 else { return [] }
            queryBudget -= 1
            RimeEngine.shared.clear(session)
            for scalar in fragment.unicodeScalars {
                guard !Task.isCancelled else { return [] }
                _ = RimeEngine.shared.step(
                    session, keyCode: Int32(scalar.value), mask: 0)
            }
            let list = RimeEngine.shared.snapshot(session)?.candidates.map(\.text) ?? []
            cache[fragment] = list
            return list
        }

        func isLatin(_ text: String) -> Bool {
            var hasLetter = false
            for scalar in text.unicodeScalars {
                if scalar.value > 127 { return false }
                if CharacterSet.letters.contains(scalar) { hasLetter = true }
            }
            return hasLetter
        }

        let shortEnglish: Set<String> = [
            "app", "mac", "ios", "ai", "ui", "api", "pdf", "ppt", "word",
            "excel", "vscode", "pro", "max", "plus", "air", "mini",
        ]
        func english(_ fragment: String, _ list: [String]) -> String? {
            func normalized(_ text: String) -> String {
                String(text.lowercased().filter { $0.isLetter || $0.isNumber })
            }
            let wanted = normalized(fragment)
            if let first = list.first, isLatin(first), normalized(first) == wanted {
                return first
            }
            if shortEnglish.contains(fragment.lowercased()) {
                return list.prefix(8).first {
                    isLatin($0) && normalized($0) == wanted
                }
            }
            return nil
        }
        func chinese(_ list: [String]) -> String? {
            list.first { text in
                text.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
            }
        }
        func hasUpper(_ text: String) -> Bool {
            text.unicodeScalars.contains { (65...90).contains($0.value) }
        }

        var results: [(text: String, score: Double)] = []
        func add(_ text: String, _ englishText: String, _ chineseText: String) {
            guard text != full, !existing.contains(text),
                  !results.contains(where: { $0.text == text }) else { return }
            var score = hasUpper(englishText) ? 3.0 : 0.0
            score += Double(englishText.count) * 0.05
            score += Double(chineseText.count) * 0.1
            results.append((text, score))
        }

        let maxSuffix = min(8, letters.count - 2)
        if maxSuffix >= 3 {
            var suffixHits = 0
            for length in stride(from: maxSuffix, through: 3, by: -1) {
                guard !Task.isCancelled, queryBudget > 0 else { return [] }
                let fragment = String(letters.suffix(length))
                guard let englishText = english(fragment, query(fragment)) else { continue }
                let prefix = String(letters.dropLast(length))
                guard prefix.count >= 2, let chineseText = chinese(query(prefix)) else { continue }
                add(chineseText + englishText, englishText, chineseText)
                suffixHits += 1
                if hasUpper(englishText) || suffixHits >= 2 { break }
            }
        }

        let maxPrefix = min(8, letters.count - 2)
        if maxPrefix >= 3 {
            var best: (english: String, chinese: String, length: Int)?
            for length in 3...maxPrefix {
                guard !Task.isCancelled, queryBudget > 0 else { return [] }
                let fragment = String(letters.prefix(length))
                guard let englishText = english(fragment, query(fragment)) else { continue }
                let suffix = String(letters.dropFirst(length))
                guard suffix.count >= 2, let chineseText = chinese(query(suffix)) else { continue }
                if best == nil || length > best!.length {
                    best = (englishText, chineseText, length)
                }
            }
            if let best {
                add(best.english + best.chinese, best.english, best.chinese)
            }
        }

        return results.sorted { $0.score > $1.score }.prefix(3).map(\.text)
    }

    private func scheduleFMPrediction(_ snap: RimeSnapshot) {
        guard Self.isPurePinyin(snap.preedit) else { return }
        guard UserPrefs.fmEnhance, composing, snap.candidates.count > 1 else { return }
        let letters = snap.preedit.filter { $0.isLetter }
        // 长句才值得端侧模型介入；短拼音交给 Rime 词频，避免无谓延迟
        guard letters.count >= 7 else { return }
        let preeditSnapshot = snap.preedit
        guard fmRequestedPreedit != preeditSnapshot else { return }
        fmRequestedPreedit = preeditSnapshot
        fmGeneration &+= 1
        let generation = fmGeneration
        let texts = snap.candidates.map(\.text)
        let context = Self.contextBeforeCaret(client)
        fmTask?.cancel()
        fmTask = Task { [weak self] in
            // 端侧模型实测 1-3s：150ms 去抖会在连续打字时排出一串很快过期的请求，
            // 结果回来时又触发候选栏刷新，表现为“预测抖动”。450ms 只对真正停顿的长句出手。
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, let self else { return }
            let stillCurrent = await MainActor.run {
                self.ownsKeyboardInput && self.lastPreedit == preeditSnapshot && self.fmGeneration == generation
            }
            guard stillCurrent else { return }
            guard let best = await FMReranker.shared.rerank(
                context: context, pinyin: preeditSnapshot.replacingOccurrences(of: " ", with: ""),
                candidates: texts), best < texts.count else { return }
            await MainActor.run {
                guard self.ownsKeyboardInput, !Task.isCancelled, self.lastPreedit == preeditSnapshot,
                      self.fmGeneration == generation else { return }
                self.fmText = texts[best]
                self.rebuildBarCandidates(keepingFocus: true)
                if self.expanded { self.rebuildGrid() } else { self.renderBar() }
                DebugLog.log("AFM3 建议 '\(texts[best])' generation=\(generation)")
            }
        }
    }

    // MARK: - 文本上屏

    private func insertText(_ text: String) {
        client?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    // MARK: - 光标矩形 / 语境

    static func caretRect(_ client: Any?) -> NSRect {
        guard let textInput = client as? IMKTextInput else { return .null }
        var rect = NSRect.null
        _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        guard !rect.isNull, rect.width >= 0, rect.height > 0 else { return .null }
        return rect
    }

    static func contextBeforeCaret(_ client: Any?) -> String {
        guard let textInput = client as? IMKTextInput else { return "" }
        let selection = textInput.selectedRange()
        guard selection.location != NSNotFound, selection.location > 0 else { return "" }
        let start = max(0, selection.location - 60)
        guard let sub = textInput.attributedSubstring(
            from: NSRange(location: start, length: selection.location - start)) else { return "" }
        return String(sub.string.suffix(60))
    }
}
