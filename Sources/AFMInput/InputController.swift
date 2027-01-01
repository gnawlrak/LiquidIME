import AppKit
import ApplicationServices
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
///   3. AFM3 推荐：已有候选原位标记 sparkle 徽标（不改顺序与焦点），新预测长句插第 2 位由 commitFMSentence 上屏
@objc(InputController)
final class InputController: IMKInputController {
    // MARK: - 共享 UI / 伴随面板状态

    static let dropletModel = CandidateDropletModel.shared
    private static var suffixSession: UInt = 0
    private static let suffixLock = NSLock()
    private static let keystrokeEpochLock = NSLock()
    private static var keystrokeEpoch: UInt64 = 0

    static func bumpKeystrokeEpoch() -> UInt64 {
        keystrokeEpochLock.lock()
        defer { keystrokeEpochLock.unlock() }
        keystrokeEpoch &+= 1
        return keystrokeEpoch
    }

    static func currentKeystrokeEpoch() -> UInt64 {
        keystrokeEpochLock.lock()
        defer { keystrokeEpochLock.unlock() }
        return keystrokeEpoch
    }

    private static func ensureSuffixSessionLocked() -> UInt {
        if suffixSession == 0 {
            suffixSession = RimeEngine.shared.createSession()
        }
        return suffixSession
    }
    static weak var lastActive: InputController?
    static var lastActiveClient: IMKTextInput? { lastActive?.client }
    private var rightOptionHoldTimer: DispatchWorkItem?
    private var rightOptionHoldActive = false
    private static var voiceMonitorWired = false
    private static weak var activeController: InputController? {
        willSet {
            if let previous = activeController, previous !== newValue {
                previous.cancelCandidateRequests()
            }
        }
    }

    static var capsLockSwitchesInputSource: () -> Bool = {
        (CFPreferencesCopyAppValue("TISRomanSwitchState" as CFString, kCFPreferencesAnyApplication) as? NSNumber)?.boolValue ?? false
    }

    static func currentInputSourceID() -> String? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let idRef = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(idRef).takeUnretainedValue() as String
    }

    static func finalizeStrandedComposition() {
        guard let controller = activeController else { return }
        DebugLog.log("输入源切离兜底提交 preedit='\(controller.preedit)' composing=\(controller.composing)")
        controller.deactivateServer(controller.client)
    }

    private final class InputSourceObserver: NSObject {
        @objc func handleInputSourceChanged(_: Notification) {
            DispatchQueue.main.async {
                let prefix = Bundle.main.bundleIdentifier ?? "com.gnawlrak.inputmethod.liquid"
                if let current = InputController.currentInputSourceID(), !current.hasPrefix(prefix) {
                    InputController.finalizeStrandedComposition()
                }
            }
        }
    }

    private static var inputSourceObserver: InputSourceObserver?

    static func startObservingInputSourceChanges() {
        guard inputSourceObserver == nil else { return }
        let observer = InputSourceObserver()
        inputSourceObserver = observer
        DistributedNotificationCenter.default().addObserver(
            observer,
            selector: #selector(InputSourceObserver.handleInputSourceChanged(_:)),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            suspensionBehavior: .deliverImmediately)
    }

    static func stopObservingInputSourceChanges() {
        guard let observer = inputSourceObserver else { return }
        DistributedNotificationCenter.default().removeObserver(observer)
        inputSourceObserver = nil
    }

    private var ownsKeyboardInput: Bool { Self.activeController === self && client != nil }

    static let gridVisibleRows = 5
    static let gridMaxPages = 6

    // MARK: - Rime 会话状态

    private weak var client: IMKTextInput?
    private var session: UInt = 0
    private var currentApp = ""
    private var activeSchemaID = RimeEngine.preferredSchema
    private var lastModifiers: NSEvent.ModifierFlags = []
    /// Rime 首次部署期间按下的键：全部吞掉排队，就绪后按顺序重放，避免首字漏进宿主
    private var pendingKeys: [(keycode: UInt32, modifiers: UInt32)] = []
    private var pendingTimer: Timer?
    private var preedit = ""
    private var lastPreedit = ""
    private var lastPage = -1
    private var composing = false
    private var lastCompositionActive = false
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
    private var rimeHighlightedText: String?

    struct BarCandidate {
        let text: String
        let rime: RimeEngine.FlatCandidate?
        var isAI: Bool
        let extra: ExtraSuggestion?

        private var learningText: String? { (extra?.consumeSyllables ?? 0) == 0 ? text : nil }

        static func arrange(_ items: [Self], for key: String, ranking: PersonalRanking,
                            prev: String? = nil,
                            keeping previous: Self?, defaultIndex: Int) -> (items: [Self], selected: Int) {
            let ordered = ranking.ordered(items, for: key, prev: prev) { $0.learningText }
            func position(of item: Self) -> Int? {
                ordered.firstIndex { $0.text == item.text && $0.extra == item.extra } ?? ordered.firstIndex { $0.text == item.text }
            }
            if let previous, let index = position(of: previous) { return (ordered, index) }
            if let text = ordered.first?.learningText, ranking.score(input: key, candidate: text, prev: prev) > 0 { return (ordered, 0) }
            if items.indices.contains(defaultIndex),
               items[defaultIndex].learningText.map({ ranking.score(input: key, candidate: $0, prev: prev) >= 0 }) ?? true,
               let index = position(of: items[defaultIndex]) { return (ordered, index) }
            return (ordered, 0)
        }
    }

    static func mergeBarCandidates(
        displayed: [RimeKit.RimeCandidate],
        rimePage: Int,
        rimeHighlighted: Int,
        preedit: String,
        ranking: PersonalRanking,
        prev: String,
        fmText: String?,
        pageBoosts: [RimeEngine.FlatCandidate],
        backfill: [RimeEngine.FlatCandidate] = [],
        personalCandidates: [ExtraSuggestion],
        decodedCandidates: [ExtraSuggestion],
        extraCandidates: [ExtraSuggestion],
        prefixCandidates: [ExtraSuggestion],
        previous: BarCandidate?,
        preserveFocus: Bool,
        hideEmoji: Bool,
        shouldLead: (String, String?) -> Bool = PinyinDecoder.shared.shouldLead(_:over:)
    ) -> (items: [BarCandidate], selected: Int) {
        let partialCommits = Set(prefixCandidates.map(\.commit))
        let key = PersonalRanking.pendingPinyin(preedit)
        let preferred = ranking.lastChoice(for: key)
        let rime = displayed.enumerated().compactMap { index, candidate -> BarCandidate? in
            guard !partialCommits.contains(candidate.text) else { return nil }
            guard candidate.text == preferred || !(hideEmoji && CharMetaStore.isEmoji(candidate.text)) else { return nil }
            let source = RimeEngine.FlatCandidate(text: candidate.text, page: rimePage, indexInPage: index)
            return BarCandidate(text: candidate.text, rime: source, isAI: false, extra: nil)
        }
        var merged = rime
        // 条格有空余时按引擎原序补后续页的文字候选(refreshBarBackfill 已滤掉表情)
        for source in backfill
        where !partialCommits.contains(source.text) && !merged.contains(where: { $0.text == source.text }) {
            merged.append(BarCandidate(text: source.text, rime: source, isAI: false, extra: nil))
        }
        // 个人词组:分段选拼过的短语,同键打全拼时补进候选(score=100 经 arrange 置顶直出)
        if let phrase = ranking.phrase(for: key),
           !phrase.isEmpty, !partialCommits.contains(phrase),
           !rime.contains(where: { $0.text == phrase }) {
            merged.append(BarCandidate(text: phrase, rime: nil, isAI: false, extra: nil))
        }
        var aiInserted = 0
        // LLM 整句预测:已有候选原位标记 ✦(不改顺序),新长句插到首选之后(不顶掉 Rime 首选)
        if let fm = fmText, !fm.isEmpty {
            if let index = merged.firstIndex(where: { $0.text == fm }) {
                merged[index].isAI = true
            } else if !partialCommits.contains(fm) {
                merged.insert(BarCandidate(text: fm, rime: nil, isAI: true, extra: nil),
                              at: min(1, merged.count))
                aiInserted = 1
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
                merged.insert(contentsOf: boosts, at: 0)
                boostCount = boosts.count
            }
        }
        var promotedLeader = false
        if !extraCandidates.isEmpty, !rime.isEmpty {
            let existing = Set(merged.map(\.text))
            var extras = extraCandidates.compactMap { suggestion -> BarCandidate? in
                guard !existing.contains(suggestion.display) else { return nil }
                return BarCandidate(text: suggestion.display, rime: nil,
                                    isAI: false, extra: suggestion)
            }
            let personal = personalCandidates.first { suggestion in
                extras.contains { $0.text == suggestion.display }
            }
            let decoded = decodedCandidates.first { suggestion in
                extras.contains { $0.text == suggestion.display }
            }
            let leaderText: String? = personal?.display
                ?? decoded.flatMap { suggestion in
                    shouldLead(suggestion.display, merged.first?.text) ? suggestion.display : nil
                }
            if let leaderText,
               let index = extras.firstIndex(where: { $0.text == leaderText }) {
                let leader = extras.remove(at: index)
                merged.insert(leader, at: 0)
                promotedLeader = true
            }
            if !extras.isEmpty {
                merged.insert(contentsOf: extras,
                              at: min(1 + aiInserted + boostCount + (promotedLeader ? 1 : 0), merged.count))
            }
        }
        let defaultIndex: Int
        if boostCount > 0 || promotedLeader {
            defaultIndex = 0
        } else {
            defaultIndex = merged.firstIndex(where: { $0.rime?.page == rimePage && $0.rime?.indexInPage == rimeHighlighted }) ?? 0
        }
        return BarCandidate.arrange(merged, for: key, ranking: ranking, prev: prev,
                                    keeping: preserveFocus ? previous : nil, defaultIndex: defaultIndex)
    }
    private var barCandidates: [BarCandidate] = []
    private var barSelection = 0
    private var barSelectionManual = false
    private var mixedCandidates: [ExtraSuggestion] = []
    private var decodedCandidates: [ExtraSuggestion] = []
    private var personalCandidates: [ExtraSuggestion] = []
    private var decodeTask: Task<Void, Never>?
    private var decodePreedit = ""
    private var feedback: (input: String, text: String, count: Int, deadline: TimeInterval)?
    private var learningClient = ""
    private var prefixCandidates: [ExtraSuggestion] = []
    private var poolPreedit = ""
    private var candidatePool: [RimeEngine.FlatCandidate] = []
    private var pageBoosts: [RimeEngine.FlatCandidate] = []
    /// 表情被隐藏后条格有空余时,从后续页补上来的文字候选(见 refreshBarBackfill)
    private var barBackfill: [RimeEngine.FlatCandidate] = []
    private var suffixPreedit = ""
    private var suffixTask: Task<Void, Never>?
    private var extraCandidates: [ExtraSuggestion] {
        var seen = Set<String>()
        return Array((personalCandidates + mixedCandidates + decodedCandidates + prefixCandidates)
            .filter { seen.insert($0.display).inserted }
            .prefix(6))
    }
    /// LLM 整句预测结果(✦ 候选,rime=nil,由 commitFMSentence 上屏)
    private var fmText: String?
    /// 词组学习轨迹:一次组词内分段选择的 (段键→词),整段音节被分段消耗完时学成个人词组
    private var learningSegments: [(key: String, word: String)] = []
    /// 回车上屏原文的计数:同一纯字母串上屏满 2 次登记为个人词条(防手滑一次就污染首选)
    private var rawTermCounts: [String: Int] = [:]
    /// 个人搭配记忆:最近一次上屏文本的最后 ≤2 个 CJK 字符(无 CJK 提交不更新)
    private var lastCommittedToken = ""
    private var fmGeneration = 0
    private var fmTask: Task<Void, Never>?
    /// 已经为哪一段 preedit 发过 AFM 请求：防止结果回写 apply → 再请求的死循环
    private var fmRequestedPreedit = ""
    private var lastMarkedText = ""
    private var lastMarkedCaret = -1
    private var lastMarkedSelStart = -1
    private var lastMarkedSelEnd = -1
    private var preeditAllSelected = false
    private var lastMarkedAllSelected = false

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
        DispatchQueue.global(qos: .utility).async { PinyinDecoder.shared.warmup() }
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
        HabitSyncManager.shared.start()
        NameSourceStore.shared.refreshIfNeeded()
        Self.ensureVoiceMonitorWired()
        DebugLog.log("Liquid 控制器初始化")
    }

    static func ensureVoiceMonitorWired() {
        guard !voiceMonitorWired else { return }
        voiceMonitorWired = true
        let monitor = VoiceTriggerMonitor.shared
        monitor.onShortPressF5 = {
            VoiceSessionController.shared.toggleFromF5(client: Self.lastActiveClient)
        }
        monitor.onLongPressSiri = {
            VoiceSessionController.shared.handleSiriLongPress()
        }
        monitor.startIfNeeded()
    }

    deinit {
        fmTask?.cancel()
        if session != 0 {
            RimeEngine.shared.destroySession(session)
        }
    }

    private static func anchorClientID(for client: IMKTextInput?) -> String {
        client?.uniqueClientIdentifierString() ?? client?.bundleIdentifier() ?? "?"
    }

    override func activateServer(_ sender: Any!) {
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode { endNameMode() }
        client = sender as? IMKTextInput
        feedback = nil
        lastCommittedToken = ""
        bindLearningClient(client)
        candidateWindow.setAnchorClient(Self.anchorClientID(for: client))
        Self.lastActive = self
        AccentStore.shared.update(bundleIdentifier: client?.bundleIdentifier())
        RimeEngine.shared.prepare()
        NameSourceStore.shared.refreshIfNeeded()
        HabitSyncManager.shared.pullHabitsIfNeeded()
        TrendingHotwordsStore.shared.refreshIfNeeded()
        ensureSession()
        if session != 0 {
            applyUserOptions()
            if let app = client?.bundleIdentifier(), !app.isEmpty {
                currentApp = app
            }
            ContextHotwordStore.shared.refresh(
                hostBundleID: currentApp,
                pid: NSWorkspace.shared.frontmostApplication?.processIdentifier
            )
        }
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
        feedback = nil
        decodeTask?.cancel()
        decodePreedit = ""
        DebugLog.log("deactivateServer preedit='\(preedit)' composing=\(composing)")
        pendingKeys.removeAll()
        pendingTimer?.invalidate()
        pendingTimer = nil
        if namePeekMode { exitNamePeek(restore: false) }
        if nameMode { endNameMode() }
        if symbolMode { endSymbolMode() }
        VoiceSessionController.shared.handleHostDeactivated()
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
        DebugLog.log("commitComposition 调入 composing=\(composing) preedit='\(preedit)'")
        // 不在宿主抖动触发的 commitComposition 中强杀进行中的语音会话
        if !VoiceSessionController.shared.isActive {
            VoiceSessionController.shared.commitOnDeactivate()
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
            DebugLog.log("commitComposition 空组词,仅清预编辑")
            clearMarkedText()
            resetComposition()
            return
        }
        DebugLog.log("commitComposition 提交原文 '\(input)'(宿主强制)")
        insertText(input)
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "Liquid")
        let prefsItem = NSMenuItem(title: "偏好设置…", action: #selector(openCloudSettings(_:)), keyEquivalent: "")
        prefsItem.target = self
        menu.addItem(prefsItem)

        let pendingCount = PermissionOnboardingWindowController.pendingRequiredCount()
        let onboardingTitle = pendingCount > 0
            ? "权限与授权引导（\(pendingCount) 项待授权）…"
            : "权限与授权引导…"
        let onboardingItem = NSMenuItem(title: onboardingTitle, action: #selector(openPermissionOnboarding(_:)), keyEquivalent: "")
        onboardingItem.target = self
        menu.addItem(onboardingItem)

        let schemas = RimeEngine.shared.availableSchemas()
        if !schemas.isEmpty {
            let schemaRoot = NSMenuItem(title: "输入方案", action: nil, keyEquivalent: "")
            let submenu = NSMenu(title: "输入方案")
            let current = (session != 0 ? RimeEngine.shared.currentSchema(session) : nil) ?? activeSchemaID
            for schema in schemas {
                let item = NSMenuItem(title: "\(schema.name) (\(schema.id))", action: #selector(selectSchemaItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = schema.id
                item.state = (schema.id == current) ? .on : .off
                submenu.addItem(item)
            }
            schemaRoot.submenu = submenu
            menu.addItem(schemaRoot)
        }

        let voiceItem = NSMenuItem(
            title: VoiceSessionController.shared.isActive ? "停止语音输入" : "开始语音输入",
            action: #selector(toggleVoiceInput(_:)),
            keyEquivalent: ""
        )
        voiceItem.target = self
        menu.addItem(voiceItem)

        let voiceModeRoot = NSMenuItem(title: "语音模式", action: nil, keyEquivalent: "")
        let voiceSubmenu = NSMenu(title: "语音模式")
        for mode in VoiceMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(selectVoiceModeItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == UserPrefs.voiceDefaultMode) ? .on : .off
            voiceSubmenu.addItem(item)
        }
        voiceModeRoot.submenu = voiceSubmenu
        menu.addItem(voiceModeRoot)

        let voicePrefsItem = NSMenuItem(title: "语音个性化…", action: #selector(openVoicePersonalization(_:)), keyEquivalent: "")
        voicePrefsItem.target = self
        menu.addItem(voicePrefsItem)

        if let lastVoice = VoiceHistoryStore.shared.latest {
            let preview = lastVoice.finalText.count > 12 ? String(lastVoice.finalText.prefix(12)) + "…" : lastVoice.finalText
            let repasteItem = NSMenuItem(
                title: "重新粘贴上次语音：\(preview)",
                action: #selector(repasteLastVoice(_:)),
                keyEquivalent: ""
            )
            repasteItem.target = self
            menu.addItem(repasteItem)
        }

        let redeployItem = NSMenuItem(title: "重新部署 Rime", action: #selector(redeployRime(_:)), keyEquivalent: "")
        redeployItem.target = self
        menu.addItem(redeployItem)

        let depItem = NSMenuItem(title: "依赖自检…", action: #selector(runDependencyCheck(_:)), keyEquivalent: "")
        depItem.target = self
        menu.addItem(depItem)

        let updateItem = NSMenuItem(title: "检查更新…", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)

        menu.addItem(.separator())

        let tradItem = NSMenuItem(title: "繁體输出", action: #selector(toggleSimplification(_:)), keyEquivalent: "")
        tradItem.target = self
        tradItem.state = UserPrefs.simplification ? .on : .off
        menu.addItem(tradItem)

        let punctItem = NSMenuItem(title: "全角标点", action: #selector(toggleFullWidthPunct(_:)), keyEquivalent: "")
        punctItem.target = self
        punctItem.state = UserPrefs.fullWidthPunct ? .on : .off
        menu.addItem(punctItem)

        let fuzzyItem = NSMenuItem(title: "模糊音（平翘舌 / n-l / 前后鼻音）", action: #selector(toggleFuzzyPinyin(_:)), keyEquivalent: "")
        fuzzyItem.target = self
        fuzzyItem.state = UserPrefs.fuzzyPinyin ? .on : .off
        menu.addItem(fuzzyItem)

        let fmItem = NSMenuItem(title: "AI 候选与整句增强", action: #selector(toggleFMEnhance(_:)), keyEquivalent: "")
        fmItem.target = self
        fmItem.state = UserPrefs.fmEnhance ? .on : .off
        menu.addItem(fmItem)

        menu.addItem(.separator())
        let userDir = NSMenuItem(title: "打开用户目录", action: #selector(openUserDirectory(_:)), keyEquivalent: "")
        userDir.target = self
        menu.addItem(userDir)
        let logs = NSMenuItem(title: "打开日志目录", action: #selector(openLogs(_:)), keyEquivalent: "")
        logs.target = self
        menu.addItem(logs)
        menu.addItem(.separator())
        let sceneName = UserPrefs.sceneRoutingEnabled
            ? " · 场景：\(SceneRouter.effectiveScene(for: currentApp).displayName)"
            : ""
        let learning = NSMenuItem(
            title: "学习记录：\(PersonalRanking.shared.entryCount) 条\(sceneName)",
            action: nil, keyEquivalent: "")
        learning.isEnabled = false
        menu.addItem(learning)
        if NameSourceStore.shared.isAvailable {
            let names = NSMenuItem(
                title: "人名库：\(NameSourceStore.shared.nameCount) 个 · 点击刷新",
                action: #selector(refreshGbrianNames(_:)), keyEquivalent: "")
            names.target = self
            menu.addItem(names)
            let namePeekHint = NSMenuItem(
                title: "人名推荐：输入中按 ⌥N 预览，再按恢复",
                action: nil, keyEquivalent: "")
            namePeekHint.isEnabled = false
            menu.addItem(namePeekHint)
            let nameHint = NSMenuItem(
                title: "人名输入：无输入时 ⌥N，Esc 退出",
                action: nil, keyEquivalent: "")
            nameHint.isEnabled = false
            menu.addItem(nameHint)
        }
        return menu
    }

    @objc private func refreshGbrianNames(_ sender: Any?) {
        NameSourceStore.shared.reload()
    }

    @objc private func openCloudSettings(_ sender: Any?) {
        CloudSettingsWindowController.shared.show()
    }

    @objc private func openPermissionOnboarding(_ sender: Any?) {
        PermissionOnboardingWindowController.shared.show()
    }

    @objc private func openVoicePersonalization(_ sender: Any?) {
        CloudSettingsWindowController.shared.showPersonalization()
    }

    @objc private func toggleVoiceInput(_ sender: Any?) {
        VoiceSessionController.shared.toggleFromF5(client: client)
    }

    @objc private func repasteLastVoice(_ sender: Any?) {
        VoiceSessionController.shared.repasteLastResult()
    }

    @objc private func selectVoiceModeItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = VoiceMode(rawValue: raw) else { return }
        VoiceSessionController.shared.setMode(mode)
    }

    @objc private func selectSchemaItem(_ sender: NSMenuItem) {
        guard let schemaID = sender.representedObject as? String else { return }
        ensureSession()
        if session != 0, RimeEngine.shared.selectSchema(session, schemaID) {
            activeSchemaID = schemaID
            applyUserOptions()
            resetComposition()
            DebugLog.log("切换输入方案: \(schemaID)")
        } else {
            RimeEngine.preferredSchema = schemaID
            activeSchemaID = schemaID
        }
    }

    @objc private func redeployRime(_ sender: Any?) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = RimeEngine.shared.redeploy()
            DispatchQueue.main.async {
                guard let self else { return }
                if ok, self.session != 0 {
                    self.activeSchemaID = RimeEngine.shared.currentSchema(self.session) ?? RimeEngine.preferredSchema
                    self.applyUserOptions()
                }
                DebugLog.log("重新部署 Rime 完成 ok=\(ok)")
            }
        }
    }

    @objc private func runDependencyCheck(_ sender: Any?) {
        DispatchQueue.main.async {
            DependencyChecker.showAlert()
        }
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        UpdateChecker.checkInteractive()
    }

    @objc private func toggleSimplification(_ sender: Any?) {
        UserPrefs.simplification = !UserPrefs.simplification
        applyUserOptions()
    }

    @objc private func toggleFullWidthPunct(_ sender: Any?) {
        UserPrefs.fullWidthPunct = !UserPrefs.fullWidthPunct
        applyUserOptions()
    }

    @objc private func toggleFuzzyPinyin(_ sender: Any?) {
        let enabled = !UserPrefs.fuzzyPinyin
        UserPrefs.fuzzyPinyin = enabled
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = RimeEngine.shared.setFuzzyPinyinEnabled(enabled, pairs: Array(UserPrefs.fuzzyPairs))
            DispatchQueue.main.async {
                if ok {
                    self?.applyUserOptions()
                }
                DebugLog.log("模糊音切换 enabled=\(enabled) ok=\(ok)")
            }
        }
    }

    @objc private func toggleFMEnhance(_ sender: Any?) {
        UserPrefs.fmEnhance = !UserPrefs.fmEnhance
    }

    private static var appFolderName: String {
        Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime" ? "LiquidIME" : "Liquid"
    }

    @objc func openUserDirectory(_ sender: Any?) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(Self.appFolderName)/Rime", isDirectory: true)
        NSWorkspace.shared.open(url)
    }

    @objc func openLogs(_ sender: Any?) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(Self.appFolderName)", isDirectory: true)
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
        bindLearningClient(inputClient)
        if event.type == .keyDown, var recent = feedback {
            feedback = nil
            if !composing, event.keyCode == 51, ProcessInfo.processInfo.systemUptime < recent.deadline,
               event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
                recent.count -= 1
                if recent.count == 0 {
                    PersonalRanking.shared.recordRejection(input: recent.input, candidate: recent.text)
                    lastCommittedToken = ""
                } else { feedback = recent }
            }
        }
        Self.activeController = self
        candidateWindow.setAnchorClient(Self.anchorClientID(for: inputClient),
                                        preservePinnedAnchor: composing)
        suffixTask?.cancel()
        // 词组轨迹守卫:组词中退格(BackSpace revert / Ctrl+BackSpace back_syllable)意味着
        // 选择历史被回退,轨迹与屏幕状态不再一致 → 作废,防学到偏差短语
        if event.type == .keyDown, event.keyCode == 51, composing {
            learningSegments = []
            pendingCrossSegment = nil
        }
        if event.type == .keyDown {
            _ = Self.bumpKeystrokeEpoch()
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
            handleRightOptionVoiceTrigger(event, modifiers: modifiers)
            return handleFlagsChanged(event, modifiers: modifiers)
        case .keyDown:
            cancelRightOptionHoldTimer()
            if event.keyCode == 105 && VoiceTriggerMonitor.shared.isHidRemapActive {
                return true
            }
            if VoiceSessionController.shared.isActive {
                switch event.keyCode {
                case 48: // Tab: 切换语音模式
                    VoiceSessionController.shared.cycleMode()
                    return true
                case 53: // Esc: 取消语音
                    VoiceSessionController.shared.cancel()
                    return true
                case 36, 76, 49: // Enter / Space: 结束聆听或确认预览
                    if case .preview = VoiceSessionController.shared.state {
                        return VoiceSessionController.shared.confirmPreviewIfNeeded()
                    }
                    if case .listening = VoiceSessionController.shared.state {
                        VoiceSessionController.shared.endHoldToTalk()
                        return true
                    }
                default:
                    break
                }
            }
            if UserPrefs.voiceEnabled,
               modifiers.intersection([.command, .option, .control, .shift]) == .option,
               event.keyCode == 6, !event.isARepeat,
               VoiceSessionController.shared.undoLastPolishToRaw(client: client) {
                return true
            }
            if UserPrefs.voiceEnabled,
               UserPrefs.voiceTriggerMode == .optionSpace,
               modifiers.intersection([.command, .option, .control, .shift]) == .option,
               event.keyCode == 49, !event.isARepeat {
                VoiceSessionController.shared.toggleFromF5(client: client)
                return true
            }
            if composing, !preedit.isEmpty, isSelectAllShortcut(event, modifiers: modifiers) {
                selectAllPreedit()
                return true
            }
            if preeditAllSelected {
                if !composing || preedit.isEmpty {
                    preeditAllSelected = false
                } else if modifiers.contains(.command) {
                    clearPreeditAllSelection()
                    return false
                } else if event.keyCode == 51 || event.keyCode == 117 || event.keyCode == 53 {
                    cancelCurrentComposition()
                    return true
                } else if isPrintableReplacementKey(event, modifiers: modifiers) {
                    return replaceAllSelectedPreedit(with: event)
                } else {
                    clearPreeditAllSelection()
                }
            }
            if modifiers.contains(.command) { return false }
            if Self.capsLockSwitchesInputSource(),
               !composing, preedit.isEmpty, !expanded, !nameMode, !namePeekMode, !symbolMode,
               modifiers.contains(.capsLock),
               !modifiers.contains(.control), !modifiers.contains(.option) {
                return false
            }
            if NameSourceStore.shared.isAvailable,
               modifiers.contains(.option),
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

    private func handleRightOptionVoiceTrigger(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) {
        guard UserPrefs.voiceEnabled, UserPrefs.voiceTriggerMode.usesRightOption else { return }
        guard event.keyCode == 61 else {
            if !modifiers.intersection([.command, .control, .shift]).isEmpty {
                cancelRightOptionHoldTimer()
            }
            return
        }
        let optionOnly = modifiers.intersection([.option, .command, .control, .shift]) == .option
        if optionOnly {
            guard rightOptionHoldTimer == nil, !rightOptionHoldActive else { return }
            // 在长按判定窗口内即同步开启预录缓冲，彻底避免前 180ms 首字被吞
            VoiceSessionController.shared.prepareHoldPreCapture()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.rightOptionHoldTimer = nil
                self.rightOptionHoldActive = true
                if self.composing && !self.preedit.isEmpty {
                    self.commitComposition(self.client)
                }
                VoiceSessionController.shared.beginHoldToTalk(client: self.client)
            }
            rightOptionHoldTimer = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        } else {
            let wasPending = (rightOptionHoldTimer != nil)
            cancelRightOptionHoldTimer()
            if wasPending && !rightOptionHoldActive {
                VoiceSessionController.shared.cancelHoldPreCapture()
            }
            if rightOptionHoldActive {
                rightOptionHoldActive = false
                VoiceSessionController.shared.endHoldToTalk()
            }
        }
    }

    private func cancelRightOptionHoldTimer() {
        rightOptionHoldTimer?.cancel()
        rightOptionHoldTimer = nil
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

        var forwardedCapsLock = false
        if changes.contains(.capsLock) {
            if Self.capsLockSwitchesInputSource() {
                DebugLog.log("flagsChanged 忽略 CapsLock(系统切换输入源) composing=\(composing) preedit='\(preedit)'")
            } else {
                if composing || (session != 0 && !(RimeEngine.shared.getInput(session) ?? "").isEmpty) {
                    commitComposition(client)
                }
                // Rime 期望在 lock mask 变化前看到 XK_Caps_Lock
                rimeModifiers ^= kLockMask.rawValue
                _ = processKey(rimeKeycode, modifiers: rimeModifiers)
                forwardedCapsLock = true
            }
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
        if forwardedCapsLock || !buffer.isEmpty {
            refreshFromRime()
        }
        return false
    }

    private func handleRimeKey(_ event: NSEvent) -> Bool {
        guard let mapped = rimeKey(for: event) else { return false }
        let handled = processKey(mapped.keycode, modifiers: mapped.modifiers)
        DebugLog.log("key kc=\(event.keyCode) handled=\(handled) preedit='\(preedit)'")
        return handled
    }

    private func isSelectAllShortcut(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.command, .option, .control, .shift])
        guard relevant == .command else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == "a" || event.keyCode == 0
    }

    private func isPrintableReplacementKey(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        let navigationOrControlCodes: Set<UInt16> = [36, 48, 49, 51, 53, 76, 117, 123, 124, 125, 126]
        guard !navigationOrControlCodes.contains(event.keyCode),
              let chars = event.characters, chars.count == 1,
              let scalar = chars.unicodeScalars.first else {
            return false
        }
        return scalar.value >= 0x21 && scalar.value <= 0x7E
    }

    private func selectAllPreedit() {
        if expanded {
            expanded = false
        }
        preeditAllSelected = true
        if let snapshot {
            showMarkedText(snapshot)
        }
        renderBar(refreshAnchor: false)
        DebugLog.log("全选预编辑 preedit='\(preedit)'")
    }

    private func clearPreeditAllSelection() {
        guard preeditAllSelected else { return }
        preeditAllSelected = false
        if let snapshot {
            showMarkedText(snapshot)
        }
        renderBar(refreshAnchor: false)
    }

    /// ⌘A 后直接打字替换：原子替换 marked text 并锁定起始锚点，避免清空重插导致 Electron 返回右漂坐标
    private func replaceAllSelectedPreedit(with event: NSEvent) -> Bool {
        guard session != 0 else { return false }
        candidateWindow.beginInPlaceReplacement()
        RimeEngine.shared.clear(session)
        lastMarkedText = ""
        lastMarkedCaret = -1
        lastMarkedSelStart = -1
        lastMarkedSelEnd = -1
        lastMarkedAllSelected = false
        preeditAllSelected = false
        resetCompositionStateWithoutHiding()
        let handled = handleRimeKey(event)
        if !handled || !composing {
            clearMarkedText()
            resetComposition()
        }
        return handled
    }

    private func resetCompositionStateWithoutHiding() {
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
        barBackfill = []
        cancelCandidateRequests()
        fmText = nil
        learningSegments = []
        dropletModel.reset()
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
        NameSourceStore.shared.refreshIfNeeded()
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
        if modifiers.contains(.command) || modifiers.contains(.control) {
            return true
        }
        // ⌥\ 再按一次 = 退出符号模式(否则模式内按 ⌥\ 会被下面的 option 吞键规则吃掉,像卡死)
        if event.keyCode == 42, modifiers.contains(.option) {
            endSymbolMode()
            return true
        }
        if modifiers.contains(.option) {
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
            // 空结果(如随手打的 v/x 等无匹配查询):直接退出,不把 "\buffer" 垃圾塞进文档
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

        // ⌃⌫ / ⌥⌫：遗忘当前高亮候选的个人学习记录
        if keyCode == 51, modifiers.contains(.control) || modifiers.contains(.option) {
            let idx = selectedBarIndex()
            if barCandidates.indices.contains(idx) {
                let text = barCandidates[idx].text
                let key = PersonalRanking.pendingPinyin(preedit)
                if !key.isEmpty, !text.isEmpty {
                    PersonalRanking.shared.forget(input: key, candidate: text)
                    DebugLog.log("忘词 key='\(key)' text='\(text)'")
                    rebuildBarCandidates(keepingFocus: false)
                    renderBar(refreshAnchor: false)
                }
            }
            return true
        }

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
                renderBar(refreshAnchor: false)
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
                renderBar(refreshAnchor: false)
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
        if keyCode == 51,
           event.modifierFlags.contains(.control) || event.modifierFlags.contains(.option) {
            if gridFlat.indices.contains(gridSelected) {
                let text = gridFlat[gridSelected].text
                let key = PersonalRanking.pendingPinyin(preedit)
                if !key.isEmpty, !text.isEmpty {
                    PersonalRanking.shared.forget(input: key, candidate: text)
                    DebugLog.log("网格忘词 key='\(key)' text='\(text)'")
                    rebuildBarCandidates(keepingFocus: false)
                    rebuildGrid(selectingID: nil)
                    renderGrid(refreshAnchor: false)
                }
            }
            return true
        }
        let rows = gridRows()
        let position = gridPosition(of: gridSelected, in: rows)
        switch keyCode {
        case 123:
            if position.col > 0, let currentRow = row(rows, position.row) {
                gridSelected = currentRow[position.col - 1]
                gridSelectionTouched = true
                renderGrid(refreshAnchor: false)
            } else if position.row > 0, let prev = row(rows, position.row - 1)?.last {
                gridSelected = prev
                gridSelectionTouched = true
                renderGrid(refreshAnchor: false)
            }
            return true
        case 124:
            if let currentRow = row(rows, position.row), position.col + 1 < currentRow.count {
                gridSelected = currentRow[position.col + 1]
                gridSelectionTouched = true
                renderGrid(refreshAnchor: false)
            } else if let next = row(rows, position.row + 1)?.first {
                gridSelected = next
                gridSelectionTouched = true
                renderGrid(refreshAnchor: false)
            }
            return true
        case 125:
            if let nextRow = row(rows, position.row + 1) {
                gridSelected = nextRow[min(position.col, nextRow.count - 1)]
                gridSelectionTouched = true
                DebugLog.log("网格 ↓ selected=\(gridSelected) row=\(position.row + 1)")
                renderGrid(refreshAnchor: false)
            }
            return true
        case 126:
            if position.row > 0, let prevRow = row(rows, position.row - 1) {
                gridSelected = prevRow[min(position.col, prevRow.count - 1)]
                gridSelectionTouched = true
                DebugLog.log("网格 ↑ selected=\(gridSelected) row=\(position.row - 1)")
                renderGrid(refreshAnchor: false)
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

    /// 词频网格首行是否按候选条排法。【未接线】2026-12-24 装机后被用户否决——「为了修复问题锁死了
    /// 同一输入时任何状态下的第一行字的排列紧密度」:展开态各行用自己的等宽排法,不为过渡去锁静止态的排布。
    /// 排法代码(CandidateFlowLayout.barRowCount / barCellWidth / gridRows(barFirstRowCount:))与断言保留
    static let gridBarFirstRow = false

    /// 词频网格首行 = 候选条那一行(2026-12-24「词的位置变化会跳」:首行换成网格等宽列后,
    /// 同一个词在展开的一瞬间横跳几十点)。首行放几个 = 紧凑条当下显示几个,按候选条自己的列表、
    /// 同一份 fittingCount 算(列表长度影响编号槽宽,不能用网格列表代替);其他分类/分组网格没有这一行。
    /// gridBarFirstRow 关着时恒为 0 = 不启用
    private func gridBarRowCount() -> Int {
        guard Self.gridBarFirstRow, gridCategory == .frequency, !gridGrouped, !gridFlat.isEmpty else { return 0 }
        let contentWidth = CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH
        return min(gridFlat.count, CandidateFlowLayout.barRowCount(
            texts: barCandidateItems().map(\.text), fontSize: UserPrefs.candidateFontSize,
            contentWidth: contentWidth))
    }

    private func gridRows() -> [[Int]] {
        guard !gridFlat.isEmpty else { return [] }
        let contentWidth = CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH
        let widths = gridFlat.map { gridTextWidth($0.text) }
        guard gridGrouped else {
            // 词频网格首行 = 候选条那一行(个数见 gridBarRowCount):数字标签、方向键的行表
            // 与视图(CandidateFlowLayout.gridRows(barFirstRowCount:))按同一份切分
            let barCount = gridBarRowCount()
            guard barCount > 0 else {
                return CandidateFlowLayout.rows(
                    textWidths: widths, contentWidth: contentWidth, maxPerRow: 6)
            }
            let rest = Array(barCount..<gridFlat.count)
            let tail = CandidateFlowLayout.rows(
                textWidths: rest.map { widths[$0] }, contentWidth: contentWidth, maxPerRow: 6)
            return [Array(0..<barCount)] + tail.map { $0.map { rest[$0] } }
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
        var merged: [BarCandidate] = []
        var mergedSelection = 0
        let activeScene = SceneRouter.effectiveScene(for: currentApp)
        (merged, mergedSelection) = Self.mergeBarCandidates(
            displayed: displayed,
            rimePage: rimePage,
            rimeHighlighted: rimeHighlighted,
            preedit: preedit,
            ranking: .shared,
            prev: lastCommittedToken,
            fmText: fmText,
            pageBoosts: pageBoosts,
            backfill: barBackfill,
            personalCandidates: personalCandidates,
            decodedCandidates: decodedCandidates,
            extraCandidates: extraCandidates,
            prefixCandidates: prefixCandidates,
            previous: previous,
            preserveFocus: barSelectionManual || keepingFocus,
            hideEmoji: Self.hidesEmoji(for: preedit) || (UserPrefs.sceneRoutingEnabled && activeScene.suppressEmojiOnNormalInput)
        )
        // 上下文热词（窗口标题/可见文本 + 剪贴板）：纯内存、受 PrivacyGuard 保护；
        // 绝不顶掉 Rime/个人学习首选 #1，插在 min(1, merged.count) 位置
        var insertedContextCount = 0
        if Self.isPurePinyin(preedit), !barSelectionManual, rimePage == 0, !merged.isEmpty {
            let hotwords = ContextHotwordStore.shared.matches(
                for: preedit,
                hostBundleID: currentApp,
                limit: activeScene.hotwordLimit,
                scene: activeScene
            )
            if !hotwords.isEmpty {
                let claimed = Set(merged.map(\.text))
                let hotItems = hotwords
                    .filter { !claimed.contains($0.display) }
                    .map { match in
                        BarCandidate(
                            text: match.display,
                            rime: nil,
                            isAI: false,
                            extra: ExtraSuggestion(display: match.display, commit: match.display, consumeSyllables: 0)
                        )
                    }
                if !hotItems.isEmpty {
                    let insertAt = min(1, merged.count)
                    merged.insert(contentsOf: hotItems, at: insertAt)
                    insertedContextCount = hotItems.count
                    if mergedSelection >= insertAt {
                        mergedSelection += hotItems.count
                    }
                }
            }
        }
        // 联网热词：精确全拼命中且 Rime 首选未能覆盖完整音节时直接置顶 #1（一次打出「安东内利」）；
        // 其余情况排在 Rime/个人首选 #1 与窗口/剪贴板热词之后，不污染 PersonalRanking
        if Self.isPurePinyin(preedit),
           !barSelectionManual,
           rimePage == 0,
           !merged.isEmpty,
           UserPrefs.trendingHotwordsEnabled,
           !PrivacyGuard.isSecureInputActive() {
            let claimed = Set(merged.map(\.text))
            let detailed = TrendingHotwordsStore.shared.detailedMatches(for: preedit, limit: 2)
                .filter { !claimed.contains($0.term) }
            if !detailed.isEmpty {
                let syllableCount = preedit.split(separator: " ").count
                let topCovered = merged.first.map { $0.text.count >= syllableCount } ?? true
                let topIsPersonal = merged.first.map { top in
                    personalCandidates.contains(where: { $0.display == top.text })
                } ?? false
                let trendingItems = detailed.map { m in
                    BarCandidate(
                        text: m.term,
                        rime: nil,
                        isAI: false,
                        extra: ExtraSuggestion(display: m.term, commit: m.term, consumeSyllables: 0)
                    )
                }
                if let first = detailed.first,
                   syllableCount >= 3,
                   !topCovered,
                   !topIsPersonal,
                   insertedContextCount == 0,
                   first.exactFullMatch,
                   first.term.count >= syllableCount,
                   first.term.contains(where: TrendingHotwordsStore.isCJK) {
                    merged.insert(trendingItems[0], at: 0)
                    if trendingItems.count > 1 {
                        let restAt = min(2, merged.count)
                        merged.insert(contentsOf: trendingItems.dropFirst(), at: restAt)
                    }
                    mergedSelection = 0
                } else {
                    let insertAt = min(1 + insertedContextCount, merged.count)
                    merged.insert(contentsOf: trendingItems, at: insertAt)
                    if mergedSelection >= insertAt {
                        mergedSelection += trendingItems.count
                    }
                }
            }
        }
        // 人名直达/混拼联想(gbrain,⌥N 同源):三档——
        //   首字母精确(900,如 zs:不可能是真词)→ 置顶;
        //   全拼精确(1000,如 diyiwei:与真词同码,曾抢「第一位」的首选)→ 让位首选插第 2;
        //   混拼(600-899,如 zhangs)→ 追加尾部。
        // consumeSyllables=0 整段上屏。只在纯拼音、手动选词未锁定时注入
        if Self.isPurePinyin(preedit), !barSelectionManual {
            let present = Set(merged.map(\.text))
            let (exact, mixed) = GbrianSync.shared.nameMatchesForTyping(for: preedit)
            func nameBar(_ m: GbrianNameMatch) -> BarCandidate {
                BarCandidate(text: m.display, rime: nil, isAI: false,
                             extra: ExtraSuggestion(display: m.display, commit: m.display, consumeSyllables: 0))
            }
            let initialsTop = exact
                .filter { $0.score == 900 && !present.contains($0.display) }
                .map(nameBar)
            let fullSecond = exact
                .filter { $0.score == 1000 && !present.contains($0.display) }
                .map(nameBar)
            let claimed = Set(merged.map(\.text))
                .union(Set(initialsTop.map(\.text)))
                .union(Set(fullSecond.map(\.text)))
            let mixedItems = mixed
                .filter { !claimed.contains($0.display) }
                .map(nameBar)
            if !fullSecond.isEmpty {
                merged.insert(contentsOf: fullSecond, at: min(1, merged.count))
            }
            if !initialsTop.isEmpty {
                merged = initialsTop + merged
            }
            merged += mixedItems
        }
        // 符号直打:输入与符号别名精确相等(≥3 字母,如 phi/fai/pai/alpha/sum)时把符号追加到
        // 候选尾部——不用记 ⌥\ 快捷键,直接打读音/别名就能上屏(Sogou/微信输入法同款习惯)
        if Self.isPurePinyin(preedit), !barSelectionManual {
            let claimed = Set(merged.map(\.text))
            merged += Self.symbolExtras(for: preedit)
                .filter { !claimed.contains($0) }
                .map { symbol in
                    BarCandidate(text: symbol, rime: nil, isAI: false,
                                 extra: ExtraSuggestion(display: symbol, commit: symbol, consumeSyllables: 0))
                }
        }
        barCandidates = merged
        barSelection = min(mergedSelection, max(0, merged.count - 1))
    }

    private func bindLearningClient(_ client: IMKTextInput?) {
        let identifier = Self.anchorClientID(for: client)
        if identifier != learningClient {
            feedback = nil
            lastCommittedToken = ""
            learningClient = identifier
        }
        PersonalRanking.shared.setHost(client?.bundleIdentifier())
    }

    private func recordSelection(_ text: String, input: String, explicit: Bool) {
        guard !input.isEmpty else { return }
        guard PrivacyGuard.allowsPersonalLearning(hostBundleID: client?.bundleIdentifier()) else {
            DebugLog.log("安全输入态跳过个人学习")
            return
        }
        PersonalRanking.shared.record(input: input, candidate: text, explicit: explicit)
        if text.count <= 12 {
            feedback = (input, text, text.count, ProcessInfo.processInfo.systemUptime + 2)
        }
        PersonalRanking.shared.recordCollocation(prev: lastCommittedToken, key: input, word: text)
        HabitSyncManager.shared.recordSelection(input: input, candidate: text)
    }

    private func gbrainNameMatches(for input: String, limit: Int = 4) -> [GbrianNameMatch] {
        let matches = NameSourceStore.shared.nameMatches(for: input, limit: limit)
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
        return PinyinIntent(preedit).needsPool
    }

    /// 普通打字流的符号直打候选:纯字母且 ≥3 字母、与符号别名精确相等(见 MathSymbols.exactMatches)。
    /// Rime 无候选时(如 phi/fai)候选条也能凭它渲染
    static func symbolExtras(for preedit: String) -> [String] {
        guard isPurePinyin(preedit) else { return [] }
        let letters = preedit.lowercased()
        guard letters.allSatisfy(\.isLetter) else { return [] }
        return MathSymbols.exactMatches(for: letters).map(\.symbol)
    }

    /// 候选条是否隐藏表情候选(表情仍在网格「表情」分类):简拼态,或 ≤4 字母的完整短音节
    /// (si/shi/san/shen——单音节时第一页 8 格里 emoji 常占 1-2 格);多音节长输入不隐藏
    static func hidesEmoji(for preedit: String) -> Bool {
        guard isPurePinyin(preedit) else { return false }
        let intent = PinyinIntent(preedit)
        if intent.needsPool { return true }
        return !intent.abbreviated && PersonalRanking.pendingPinyin(preedit).count <= 4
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

    /// 表情被隐藏后条格有空余时,从后续页按引擎原序补文字候选上来,条尽量满格
    /// (2026-12-24 用户:「a」只剩 5 个、留白一半——该页 8 格里 3 格是表情)。跳过表情;
    /// 后续页的英文词与「o」条里本就会出现的 of/ok/on 同一处理,不另设门槛
    private func refreshBarBackfill(_ snap: RimeSnapshot) {
        let key = snap.preedit
        let pageTexts = Set(snap.candidates.map(\.text))
        let visible = snap.candidates.filter { !CharMetaStore.isEmoji($0.text) }.count
        guard snap.page == 0, Self.hidesEmoji(for: key), visible > 0,
              visible < CandidateBarMetrics.maxItems else {
            barBackfill = []
            return
        }
        if poolPreedit != key {
            let (flat, _) = RimeEngine.shared.collectCandidates(session, maxPages: Self.gridMaxPages)
            var seen = Set<String>()
            candidatePool = flat.filter { !$0.text.isEmpty && seen.insert($0.text).inserted }
            poolPreedit = key
        }
        barBackfill = Array(candidatePool.filter {
            !pageTexts.contains($0.text) && !CharMetaStore.isEmoji($0.text)
        }.prefix(CandidateBarMetrics.maxItems - visible))
    }

    static func boosts(from pool: [RimeEngine.FlatCandidate], outside pageTexts: Set<String>, for key: String,
                       short: Bool, ranking: PersonalRanking) -> [RimeEngine.FlatCandidate] {
        let preferred = ranking.lastChoice(for: key)
        var ranked: [(source: RimeEngine.FlatCandidate, score: Int)] = []
        for source in pool where !pageTexts.contains(source.text) {
            let text = source.text
            guard text == preferred || (short && !CharMetaStore.isEmoji(text)) else { continue }
            let learned = ranking.score(input: key, candidate: text)
            let common = short ? CommonPhrases.rank(text) : 0
            guard learned > 0 || common > 0 else { continue }
            ranked.append((source, learned * 10_000 + common))
        }
        return ranked.sorted { $0.score > $1.score }.prefix(3).map(\.source)
    }

    private func selectedBarIndex() -> Int {
        return min(max(0, barSelection), max(0, barCandidates.count - 1))
    }

    // MARK: - Rime 调用

    private func ensureSession() {
        guard session == 0, RimeEngine.shared.isReady else { return }
        session = RimeEngine.shared.createSession()
        if session != 0 {
            activeSchemaID = RimeEngine.shared.currentSchema(session) ?? RimeEngine.preferredSchema
            applyUserOptions()
            DebugLog.log("Rime 会话建立 id=\(session) schema=\(activeSchemaID)")
        }
    }

    private func applyUserOptions() {
        guard session != 0 else { return }
        let fullWidth = UserPrefs.fullWidthPunct
        RimeEngine.shared.setOption(session, "ascii_punct", !fullWidth)
        RimeEngine.shared.setOption(session, "traditionalization", UserPrefs.simplification)
        RimeEngine.shared.setOption(session, "simplification", UserPrefs.simplification)
    }

    private func processKey(_ keycode: UInt32, modifiers: UInt32) -> Bool {
        guard session != 0 else { return false }
        if keycode == 32, barSelectionManual, let selected = barCandidates.indices.contains(selectedBarIndex())
            ? barCandidates[selectedBarIndex()] : nil, let source = selected.rime {
            let step = RimeEngine.shared.selectAt(
                session, page: source.page, indexInPage: source.indexInPage,
                currentPage: currentPageForSelection(), expectedText: source.text)
            if step.handled {
                if let commit = step.commit, !commit.isEmpty {
                    insertText(commit)
                    clearMarkedText()
                    resetComposition()
                } else if let snap = step.snapshot {
                    apply(snap)
                }
                return true
            }
        }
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
        let preeditChanged = snap.preedit != lastPreedit
        // 展开态下拼音变了(选字/续打):下面 renderBar 会启动收起
        let collapseFollows = expanded && preeditChanged
        if preeditChanged {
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
            barBackfill = []
            cancelCandidateRequests()
            fmText = nil
            preeditAllSelected = false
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
        // 组词锚点钉住:组词开始重置锚点(首帧立即落位),组词期间插入点前移/文本框滚动不跟——
        // 苹果官方候选窗组词期间不跟光标;组词结束解钉
        if composing != lastCompositionActive {
            if composing { candidateWindow.resetAnchor() }
            candidateWindow.anchorPinned = false
            lastCompositionActive = composing
        }
        displayed = snap.candidates
        rimeHighlighted = snap.highlighted
        rimeHighlightedText = snap.candidates.indices.contains(snap.highlighted)
            ? snap.candidates[snap.highlighted].text
            : nil
        rimePage = snap.page
        rimeLastPage = snap.isLastPage
        refreshPageBoosts(snap)
        refreshBarBackfill(snap)
        if snap.page == 0, Self.isPurePinyin(snap.preedit), caretIsAtEnd {
            let key = PersonalRanking.pendingPinyin(snap.preedit)
            personalCandidates = PersonalRanking.shared.suggestions(for: key, limit: 3).map {
                ExtraSuggestion(display: $0, commit: $0, consumeSyllables: 0)
            }
            if allowFM { scheduleDecoder(snap, input: key) }
        } else {
            decodeTask?.cancel()
            decodePreedit = ""
            decodedCandidates = []
            personalCandidates = []
        }
        rebuildBarCandidates()
        scheduleExtraCandidates(snap, immediate: collapseFollows)
        if pageChanged && expanded {
            rebuildGrid(selectingID: nil)
        }

        if snap.isAsciiMode || (!snap.isComposing && snap.preedit.isEmpty) {
            candidateWindow.anchorPinned = false
            clearMarkedText()
            hideCandidates()
            return
        }

        showMarkedText(snap)
        let shouldRefreshAnchor = preeditChanged || !candidateWindow.isVisible
        if expanded {
            renderGrid(refreshAnchor: shouldRefreshAnchor)
            candidateWindow.anchorPinned = composing
        } else if !displayed.isEmpty || !barCandidates.isEmpty {
            renderBar(refreshAnchor: shouldRefreshAnchor)
            candidateWindow.anchorPinned = composing
            // 网格还在收起途中(选字/续打让拼音变了):把正在收缩的网格换成新候选,收起第一帧
            // 画出的就是新候选——不再先缩旧网格、落位才换行(2026-12-24 用户:新候选慢一步出现)
            if preeditChanged { refreshCollapsingGrid(collect: true) }
            if allowFM {
                scheduleFMPrediction(snap)
            }
        } else {
            candidateWindow.anchorPinned = false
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
           selStart == lastMarkedSelStart, selEnd == lastMarkedSelEnd,
           preeditAllSelected == lastMarkedAllSelected {
            return
        }
        lastMarkedText = snap.preedit
        lastMarkedCaret = caret
        lastMarkedSelStart = selStart
        lastMarkedSelEnd = selEnd
        lastMarkedAllSelected = preeditAllSelected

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

        let selectionRange: NSRange
        if preeditAllSelected {
            attr.addAttributes([
                .backgroundColor: NSColor.selectedTextBackgroundColor,
                .foregroundColor: NSColor.selectedTextColor
            ], range: whole)
            selectionRange = whole
        } else {
            selectionRange = NSRange(location: min(caret, attr.length), length: 0)
        }

        client.setMarkedText(
            attr,
            selectionRange: selectionRange,
            replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    private func clearMarkedText() {
        let hadMarkedText = !lastMarkedText.isEmpty
        lastMarkedText = ""
        lastMarkedCaret = -1
        lastMarkedSelStart = -1
        lastMarkedSelEnd = -1
        lastMarkedAllSelected = false
        guard hadMarkedText else { return }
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

    private func renderBar(refreshAnchor: Bool = true) {
        guard !nameMode, !namePeekMode else { return }
        guard let snap = snapshot, !displayed.isEmpty else {
            hideCandidates()
            return
        }
        let barItems: [CandidateItem]
        let barSelected: Int
        if preeditAllSelected {
            barItems = [CandidateItem(
                index: 0,
                text: "已全选 · ⌫ 删除 / 直接输入替换",
                isAI: false,
                isPlaceholder: true
            )]
            barSelected = -1
        } else {
            barItems = barCandidateItems()
            barSelected = min(selectedBarIndex(), max(0, barItems.count - 1))
        }
        let shouldQueryCaret = (refreshAnchor && !candidateWindow.anchorPinned) || !candidateWindow.hasValidAnchor
        let caret = shouldQueryCaret
            ? Self.caretRect(client, allowFallbacks: !candidateWindow.hasValidAnchor)
            : .null
        candidateWindow.show(
            barItems: barItems,
            barSelectedIndex: barSelected,
            gridItems: [],
            gridSelectedIndex: -1,
            expanded: false,
            droplet: dropletModel,
            caretRect: caret,
            refreshAnchor: shouldQueryCaret,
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
        DebugLog.log("候选条 preedit='\(snap.preedit)' \(barItems.map { $0.text }.joined(separator: "|")) sel=\(barSelected)")
    }

    private func renderGrid(refreshAnchor: Bool = true) {
        guard expanded, !nameMode, !namePeekMode else { return }
        let position = gridPosition(of: gridSelected, in: gridRows())
        let items = gridCandidateItems(activeRow: position.row)
        let shouldQueryCaret = (refreshAnchor && !candidateWindow.anchorPinned) || !candidateWindow.hasValidAnchor
        let caret = shouldQueryCaret
            ? Self.caretRect(client, allowFallbacks: !candidateWindow.hasValidAnchor)
            : .null
        candidateWindow.show(
            barItems: [],
            barSelectedIndex: -1,
            gridItems: items,
            gridSelectedIndex: gridSelected,
            expanded: true,
            droplet: dropletModel,
            caretRect: caret,
            refreshAnchor: shouldQueryCaret,
            selectedCategory: gridCategory,
            gridGrouped: gridGrouped,
            barFirstRowCount: gridBarRowCount(),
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
                          isAI: candidate.isAI || isAFMRecommendation(candidate.text))
        }
    }

    private func isAFMRecommendation(_ text: String) -> Bool {
        UserPrefs.fmEnhance && text == fmText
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
                isAI: c.isAI || isAFMRecommendation(c.text),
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
        decodeTask?.cancel()
        decodePreedit = ""
        decodedCandidates = []
        personalCandidates = []
        suffixTask?.cancel()
        suffixPreedit = ""
        fmTask?.cancel()
        fmGeneration &+= 1
        fmRequestedPreedit = ""
    }

    private func expandGrid() {
        guard session != 0, !displayed.isEmpty else { return }
        var currentPage = rimePage
        if gridRaw.isEmpty {
            let flat: [RimeEngine.FlatCandidate]
            if poolPreedit == preedit && !candidatePool.isEmpty {
                flat = candidatePool
            } else {
                let collected = RimeEngine.shared.collectCandidates(session, maxPages: Self.gridMaxPages)
                flat = collected.0
                currentPage = collected.1
            }
            guard !flat.isEmpty else { return }
            gridRaw = makeGridEntries(flat)
        }
        let targetID = selectedBarGridID
        gridSelectionTouched = barSelectionManual
        gridSelected = 0
        expanded = true
        // 新网格从顶部开始,见 CandidateDropletModel.resetGridScroll
        dropletModel.resetGridScroll()
        rebuildGrid(selectingID: targetID)
        DebugLog.log("展开网格 raw=\(gridRaw.count) category=\(gridCategory.rawValue) shown=\(gridFlat.count) selected=\(gridSelected) currentPage=\(currentPage)")
    }

    /// 条行候选在网格里的 id
    private func barGridID(_ item: BarCandidate) -> String {
        item.rime.map { "\($0.page):\($0.indexInPage)" } ?? "suffix:\(item.extra?.commit ?? item.text)"
    }

    /// 条行当前选中的候选在网格里的 id(展开/收起中换网格时让网格选中同一个候选)
    private var selectedBarGridID: String? {
        guard barCandidates.indices.contains(selectedBarIndex()) else { return nil }
        return barGridID(barCandidates[selectedBarIndex()])
    }

    /// 收起时把网格当前选中的候选映射回可见条行下标;不可见则返回 nil
    static func collapsedBarSelectionIndex(
        selectedGridID: String,
        selectedGridText: String,
        barItemIDs: [String],
        barItemTexts: [String],
        visibleBarCount: Int
    ) -> Int? {
        let limit = min(visibleBarCount, min(barItemIDs.count, barItemTexts.count))
        guard limit > 0 else { return nil }
        if let idMatch = barItemIDs.prefix(limit).firstIndex(of: selectedGridID) {
            return idMatch
        }
        return barItemTexts.prefix(limit).firstIndex(of: selectedGridText)
    }

    private func makeGridEntries(_ flat: [RimeEngine.FlatCandidate]) -> [GridEntry] {
        let store = CharMetaStore.shared
        return flat.map { c in
            let meta = store.meta(for: c.text)
            return GridEntry(
                text: c.text, page: c.page, indexInPage: c.indexInPage,
                strokes: meta?.strokes, radicalNumber: meta?.radicalNumber,
                decomp: meta?.decomp, radical: meta?.radical,
                isEmoji: store.isEmoji(c.text), detail: nil)
        }
    }

    /// 把仍在屏上的收起中网格换成当前拼音的候选(collect=false 时复用已收集的 gridRaw,
    /// 供补选到达后同步)。须与启动收起在同一轮运行循环内调用:收起第一帧画出的就是新候选
    private func refreshCollapsingGrid(collect: Bool) {
        guard session != 0, candidateWindow.isCollapsing else { return }
        if collect {
            guard !displayed.isEmpty else { return }
            gridRaw = makeGridEntries(RimeEngine.shared.collectCandidates(session, maxPages: Self.gridMaxPages).0)
            gridSelected = 0
            gridSelectionTouched = false
            dropletModel.resetGridScroll()
        }
        guard !gridRaw.isEmpty else { return }
        rebuildGrid(selectingID: selectedBarGridID)
        candidateWindow.replaceCollapsingGrid(
            items: gridCandidateItems(activeRow: 0), selectedIndex: gridSelected,
            selectedCategory: gridCategory, gridGrouped: gridGrouped)
        DebugLog.log("收起中换网格 entries=\(gridFlat.count) selected=\(gridSelected)")
    }

    private func collapseGrid() {
        guard expanded else { return }
        let selectedEntry = currentExpandedEntry()
        let wasTouched = gridSelectionTouched
        expanded = false
        gridSelectionTouched = false
        gridSelected = 0
        if let selectedEntry, !barCandidates.isEmpty {
            let visibleCount = CandidateBarMetrics.fittingCount(
                barCandidateItems(), width: CandidatePanelLayout.preferredWidth,
                fontSize: UserPrefs.candidateFontSize)
            if let idx = Self.collapsedBarSelectionIndex(
                selectedGridID: gridID(selectedEntry),
                selectedGridText: selectedEntry.text,
                barItemIDs: barCandidates.map(barGridID),
                barItemTexts: barCandidates.map(\.text),
                visibleBarCount: visibleCount
            ) {
                barSelection = idx
                barSelectionManual = wasTouched || idx > 0
            } else if wasTouched || barSelection >= visibleCount {
                barSelection = 0
                barSelectionManual = false
            }
        }
        if snapshot != nil && !barCandidates.isEmpty {
            renderBar(refreshAnchor: false)
        } else {
            refreshFromRime()
        }
    }

    private func selectGrid(_ index: Int, explicit: Bool = true) {
        guard index >= 0, index < gridFlat.count else { return }
        let candidate = gridFlat[index]
        if let extra = candidate.extra {
            commitExtraSuggestion(extra, explicit: explicit)
        } else if candidate.page < 0 {
            commitFMSentence(candidate.commitText ?? candidate.text, explicit: explicit)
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
            if let phrase = PersonalRanking.shared.phrase(for: PersonalRanking.pendingPinyin(preedit)),
               !phrase.isEmpty, !partialCommits.contains(phrase),
               !entries.contains(where: { $0.text == phrase }) {
                entries.append(GridEntry(
                    text: phrase, page: -1, indexInPage: -2,
                    strokes: nil, radicalNumber: nil, decomp: nil, radical: nil,
                    isEmoji: false, commitText: phrase))
            }
            if let fm = fmText, !fm.isEmpty {
                if let index = entries.firstIndex(where: { $0.text == fm }) {
                    entries[index].isAI = true
                } else if !partialCommits.contains(fm) {
                    entries.insert(GridEntry(
                        text: fm, page: -1, indexInPage: -1,
                        strokes: nil, radicalNumber: nil, decomp: nil, radical: nil,
                        isEmoji: false, commitText: fm, isAI: true),
                        at: min(1, entries.count))
                }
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
            entries = PersonalRanking.shared.ordered(entries, for: PersonalRanking.pendingPinyin(preedit), prev: lastCommittedToken) {
                ($0.extra?.consumeSyllables ?? 0) == 0 ? $0.text : nil
            }
            // 网格首行顺序 = 候选条顺序:条与网格是两条独立组装管线(偏好提升/前缀补全/✦整句
            // 的插入位置各不相同),不对齐就会出现"条里第 1、展开变第 2"的索引跳变。
            // 首行直接由 barCandidates 映射(commitText 仅在无 Rime 源时设置,保证 gridID 与
            // 条的 targetID 对得上),首行未覆盖的条目按排序结果跟在后面
            let barEntries: [GridEntry] = barCandidates.map { b in
                GridEntry(
                    text: b.text,
                    page: b.rime?.page ?? -1,
                    indexInPage: b.rime?.indexInPage ?? -1,
                    strokes: nil, radicalNumber: nil, decomp: nil, radical: nil,
                    isEmoji: false,
                    commitText: b.rime == nil ? (b.extra?.commit ?? b.text) : nil,
                    extra: b.extra, isAI: b.isAI)
            }
            let barTexts = Set(barEntries.map(\.text))
            entries = barEntries + entries.filter { !barTexts.contains($0.text) }
        }
        gridFlat = entries
        if let targetID, let pos = entries.firstIndex(where: { gridID($0) == targetID }) {
            gridSelected = pos
        } else {
            gridSelected = min(gridSelected, max(0, entries.count - 1))
        }
        renderGrid(refreshAnchor: !candidateWindow.hasValidAnchor)
    }

    private func selectBar(_ position: Int, explicit: Bool = true) {
        guard barCandidates.indices.contains(position) else { return }
        let candidate = barCandidates[position]
        if let source = candidate.rime {
            selectRimeCandidate(source, explicit: explicit)
        } else if let extra = candidate.extra {
            commitExtraSuggestion(extra, explicit: explicit)
        } else {
            // ✦ LLM 整句 / 个人词组:均无 Rime 源,整段作废组词直接上屏
            commitFMSentence(candidate.text, explicit: explicit)
        }
    }

    /// LLM 整句候选（rime=nil）上屏：作废当前组词，直接插入预测句
    private func commitFMSentence(_ text: String, explicit: Bool) {
        guard !text.isEmpty, session != 0 else { return }
        // record 先于 insert:搭配记忆的 prev 应是本次提交之前的那次上屏
        recordSelection(text, input: PersonalRanking.pendingPinyin(preedit), explicit: explicit)
        RimeEngine.shared.clear(session)
        clearMarkedText()
        insertText(text)
        resetComposition()
        DebugLog.log("整句候选上屏 '\(text)' explicit=\(explicit)")
    }

    /// 分段选拼整句：≥2 段且全键连写 ≥4 字母才学，避免误学碎片
    private func learnPhraseFromSegments() {
        guard learningSegments.count >= 2 else { return }
        let key = learningSegments.map { $0.key }.joined()
        let phrase = learningSegments.map { $0.word }.joined()
        guard key.count >= 4, phrase.count >= 2 else { return }
        PersonalRanking.shared.learnPhrase(key: key, phrase: phrase)
        DebugLog.log("词组学习 '\(phrase)' ← " + learningSegments.map { "\($0.key)/\($0.word)" }.joined(separator: " + "))
    }

    /// 跨上屏词组学习:上一次上屏的 (段键→词) 在 10 秒内与本次组合成短语,键 = 用户实际打的键
    /// (shal/shale 都行)。分两次组词上屏的词组(啥→了)此前完全不学——词组学习只在
    /// 一次组词内连选多段时触发,而搭配记忆只能给已有候选排序、造不出新候选。
    /// 一次即学(搜狗/Rime encode_commit_history 同款语义):跨上屏配对只会由刻意的
    /// 两步选字形成,本身就是用户真实文本;防污染靠 ⌃⌫ 忘词 + 只对精确键串生效 + 5000 上限
    private var pendingCrossSegment: (key: String, word: String)?
    private var pendingCrossCommitAt: TimeInterval = 0

    /// 纯决策:上一上屏段 + 本次上屏段是否组成可学短语(10 秒窗口/组合键 4-24 字母/短语 2-12 字)
    static func crossCommitPair(
        pending: (key: String, word: String)?, elapsed: TimeInterval,
        key: String, word: String
    ) -> (key: String, phrase: String)? {
        guard let previous = pending, elapsed <= 10 else { return nil }
        let joinedKey = previous.key + key
        let joinedPhrase = previous.word + word
        guard (4...24).contains(joinedKey.count), (2...12).contains(joinedPhrase.count) else { return nil }
        return (joinedKey, joinedPhrase)
    }

    private func learnCrossCommitPhrase(key: String, word: String) {
        defer {
            pendingCrossSegment = (key, word)
            pendingCrossCommitAt = ProcessInfo.processInfo.systemUptime
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - pendingCrossCommitAt
        guard let pair = Self.crossCommitPair(pending: pendingCrossSegment, elapsed: elapsed,
                                              key: key, word: word) else { return }
        PersonalRanking.shared.learnPhrase(key: pair.key, phrase: pair.phrase)
        DebugLog.log("跨上屏词组学习 '\(pair.phrase)' ← \(pendingCrossSegment!.key)/\(pendingCrossSegment!.word) + \(key)/\(word)")
    }

    private func commitExtraSuggestion(_ suggestion: ExtraSuggestion, explicit: Bool) {
        let syllables = preedit.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let consume = suggestion.consumeSyllables
        if consume == 0 {
            recordSelection(suggestion.commit, input: PersonalRanking.pendingPinyin(preedit), explicit: explicit)
            // 前缀/候选补全也接入跨上屏学习链(此前这条路径完全不学:6 选前缀啥 + 1 选了
            // 打出的 啥了 永远学不成 shale→啥了)
            learnCrossCommitPhrase(key: PersonalRanking.pendingPinyin(preedit), word: suggestion.commit)
            insertText(suggestion.commit)
            if session != 0 { RimeEngine.shared.clear(session) }
            clearMarkedText()
            resetComposition()
            return
        }
        guard consume > 0, consume < syllables.count, session != 0, caretIsAtEnd else { return }
        learningSegments = []
        let remaining = syllables.dropFirst(consume).joined()
        let consumedKey = PersonalRanking.consumedInput(before: preedit, remaining: remaining)
        recordSelection(suggestion.commit, input: consumedKey, explicit: explicit)
        // 前缀上屏是跨上屏链条的一环:6 选「啥」(consume=1) 后再选「了」,组合成 shale→啥了
        learnCrossCommitPhrase(key: consumedKey, word: suggestion.commit)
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
        // 词组学习轨迹:累积每段 (段键→词);整段音节被分段消耗完时学成个人词组
        if !input.isEmpty {
            learningSegments.append((key: input, word: source.text))
        }
        if let commit = step.commit, !commit.isEmpty {
            if remaining.isEmpty {
                learnPhraseFromSegments()
                // 跨上屏链条:以整段组词的 (键→词) 与上一次上屏组合学习,并作为下一环的待组合段
                // (多段组词一次上屏时 input 只是最后一段的键,必须用全段拼接)
                let wholeKey = learningSegments.map { $0.key }.joined()
                let wholeWord = learningSegments.map { $0.word }.joined()
                learningSegments = []
                if !wholeKey.isEmpty, !wholeWord.isEmpty {
                    learnCrossCommitPhrase(key: wholeKey, word: wholeWord)
                }
            }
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
        learningSegments = []   // 拼音原文上屏 = 放弃分段流,词组轨迹作废
        pendingCrossSegment = nil
        let raw = RimeEngine.shared.getInput(session) ?? preedit
        if !raw.isEmpty {
            insertText(raw)
            // 专有名词记忆:回车上屏的纯字母原文(hermes 这类词库没有的词)满 2 次登记为
            // 个人词条——此前这条路完全绕过学习,输 n 次也记不住。explicit record →
            // englishTerms + 别名 + lastChoice,之后直打经 personal leader 置顶
            let letters = raw.lowercased()
            if (2...24).contains(letters.count), letters.allSatisfy({ $0.isASCII && $0.isLetter }) {
                let count = (rawTermCounts[letters] ?? 0) + 1
                rawTermCounts[letters] = count
                if count >= 2 {
                    recordSelection(raw, input: letters, explicit: true)
                }
            }
        }
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    private func cancelCurrentComposition() {
        guard session != 0 else { return }
        learningSegments = []   // Esc 取消,词组轨迹作废
        pendingCrossSegment = nil
        RimeEngine.shared.clear(session)
        clearMarkedText()
        resetComposition()
    }

    private func resetComposition() {
        resetCompositionStateWithoutHiding()
        lastCompositionActive = false
        candidateWindow.anchorPinned = false
        preeditAllSelected = false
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

    private func scheduleDecoder(_ snap: RimeSnapshot, input: String) {
        guard RimeEngine.isFullPinyinSchema(activeSchemaID) else { return }
        guard input.count >= 3, !snap.preedit.contains("'"), !snap.candidates.isEmpty else { return }
        guard decodePreedit != snap.preedit else { return }
        decodePreedit = snap.preedit
        decodeTask?.cancel()
        let context = lastCommittedToken
        let known = snap.candidates.map(\.text)
        let terms = PersonalRanking.shared.englishTerms
        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            do { try await Task.sleep(nanoseconds: 35_000_000) } catch { return }
            let results = PinyinDecoder.shared.alternatives(input: input, context: context, existing: known,
                                                            terms: terms, useModel: true)
            guard !Task.isCancelled, !results.isEmpty else { return }
            await MainActor.run { [weak self] in
                guard let self, self.ownsKeyboardInput, !Task.isCancelled, self.composing,
                      self.lastPreedit == snap.preedit, self.rimePage == 0, self.caretIsAtEnd,
                      !self.barSelectionManual, !self.expanded, !self.namePeekMode, !self.nameMode,
                      !self.symbolMode else { return }
                self.decodedCandidates = results.map { ExtraSuggestion(display: $0, commit: $0, consumeSyllables: 0) }
                self.rebuildBarCandidates(keepingFocus: false)
                self.renderBar(refreshAnchor: false)
            }
        }
    }

    private func scheduleExtraCandidates(_ snap: RimeSnapshot, immediate: Bool = false) {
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
        let epoch = Self.currentKeystrokeEpoch()
        // 收起途中不等防抖:条行马上要露出来,补选晚一步 = 条先出一版、下一帧又跳一次
        let collapsing = immediate || candidateWindow.isCollapsing
        suffixTask = Task.detached(priority: .utility) { [weak self] in
            if !collapsing {
                try? await Task.sleep(nanoseconds: learnedPrefixes.isEmpty ? 300_000_000 : 120_000_000)
            }
            guard !Task.isCancelled, Self.currentKeystrokeEpoch() == epoch else { return }
            Self.suffixLock.lock()
            let auxiliary = Self.ensureSuffixSessionLocked()
            Self.suffixLock.unlock()
            guard auxiliary != 0, !Task.isCancelled, Self.currentKeystrokeEpoch() == epoch else { return }
            DebugLog.log("suffix lookup start")
            let startedAt = Date()
            let mixed = Self.lookupMixedCandidates(
                session: auxiliary, raw: raw, existing: existing, full: full,
                expectedEpoch: epoch
            ).map {
                ExtraSuggestion(display: $0, commit: $0, consumeSyllables: 0)
            }
            guard !Task.isCancelled, Self.currentKeystrokeEpoch() == epoch else { return }
            let prefixes = mixed.isEmpty || !learnedPrefixes.isEmpty
                ? Self.lookupPrefixCandidates(
                    session: auxiliary, syllables: syllables, existing: existing, full: full,
                    learned: learnedPrefixes, includeUnlearned: mixed.isEmpty,
                    expectedEpoch: epoch)
                : []
            let elapsed = String(format: "%.0f", -startedAt.timeIntervalSinceNow * 1000)
            DebugLog.log("extra lookup done \(elapsed)ms mixed=\(mixed.count) prefixes=\(prefixes.count) canceled=\(Task.isCancelled)")
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.ownsKeyboardInput, !Task.isCancelled,
                      self.lastPreedit == preeditSnapshot else { return }
                if mixed.isEmpty && prefixes.isEmpty && self.mixedCandidates.isEmpty && self.prefixCandidates.isEmpty {
                    return
                }
                self.mixedCandidates = mixed
                self.prefixCandidates = prefixes
                guard !self.namePeekMode, !self.nameMode else { return }
                self.rebuildBarCandidates(keepingFocus: true)
                if self.expanded {
                    self.rebuildGrid(selectingID: nil)
                } else if self.candidateWindow.isCollapsing && !self.gridFlat.isEmpty {
                    // 收起中的网格与落位后的条行一起同步,免得落到条行时候选再跳一次
                    self.renderBar(refreshAnchor: false)
                    self.refreshCollapsingGrid(collect: false)
                } else {
                    self.renderBar(refreshAnchor: false)
                }
            }
        }
    }

    /// 长拼音停手后，从前往后用 1-5 个音节查短语。
    /// 选中前缀短语时只提交这段，剩余拼音继续留在组合里。
    static func lookupPrefixCandidates(
        session: UInt, syllables: [String], existing: Set<String>, full: String,
        learned: [Int: String] = [:], includeUnlearned: Bool = true,
        expectedEpoch: UInt64? = nil
    ) -> [ExtraSuggestion] {
        guard session != 0, !Task.isCancelled else { return [] }
        if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
        suffixLock.lock()
        defer { suffixLock.unlock() }
        if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
        guard syllables.count >= 3 || !learned.isEmpty else { return [] }
        let longest = min(5, syllables.count - 1)
        guard longest >= 1 else { return [] }
        var queryBudget = 8

        func query(_ length: Int) -> [String] {
            guard !Task.isCancelled, queryBudget > 0 else { return [] }
            if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
            queryBudget -= 1
            let prefix = syllables.prefix(length).joined()
            RimeEngine.shared.clear(session)
            for scalar in prefix.unicodeScalars {
                guard !Task.isCancelled else { return [] }
                if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
                _ = RimeEngine.shared.step(
                    session, keyCode: Int32(scalar.value), mask: 0)
            }
            if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
            var list = RimeEngine.shared.snapshot(session)?.candidates.map(\.text) ?? []
            if let choice = learned[length], !list.contains(choice) {
                if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
                list = RimeEngine.shared.collectCandidates(session, maxPages: 2).0.map(\.text)
            }
            DebugLog.log("prefix lookup len=\(length) pinyin='\(prefix)' list=\(list.prefix(5).joined(separator: "|"))")
            return list
        }

        var found: [ExtraSuggestion] = []
        let ordinaryLengths = includeUnlearned ? (1...longest).reversed().filter { learned[$0] == nil } : []
        for length in learned.keys.sorted(by: >) + ordinaryLengths {
            guard !Task.isCancelled, queryBudget > 0 else { break }
            if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
            guard length > 0, length < syllables.count else { continue }
            let candidates = query(length)
            let choice = learned[length].flatMap { candidates.contains($0) ? $0 : nil }
            guard let text = choice ?? candidates.first, !text.isEmpty, text != full,
                  !CharMetaStore.isEmoji(text) else { continue }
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
        session: UInt, raw: String, existing: Set<String>, full: String,
        expectedEpoch: UInt64? = nil
    ) -> [String] {
        guard session != 0, !Task.isCancelled else { return [] }
        if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
        let letters = String(raw.lowercased().filter { $0.isASCII && $0.isLetter })
        guard letters.count >= 4, letters.count <= 28 else { return [] }
        suffixLock.lock()
        defer { suffixLock.unlock() }
        if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }

        var cache: [String: [String]] = [:]
        var queryBudget = 10
        func query(_ fragment: String) -> [String] {
            if let hit = cache[fragment] { return hit }
            guard !Task.isCancelled, queryBudget > 0 else { return [] }
            if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
            queryBudget -= 1
            RimeEngine.shared.clear(session)
            for scalar in fragment.unicodeScalars {
                guard !Task.isCancelled else { return [] }
                if let expectedEpoch, currentKeystrokeEpoch() != expectedEpoch { return [] }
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
        let hostID = client?.bundleIdentifier()
        guard PrivacyGuard.allowsCloudOrLLM(hostBundleID: hostID) else {
            DebugLog.log("AI 跳过: 安全输入态或敏感应用(\(hostID ?? "-"))")
            return
        }
        let letters = snap.preedit.filter { $0.isLetter }
        let intent = PinyinIntent(snap.preedit)
        guard letters.count >= 2, caretIsAtEnd, !barSelectionManual, !expanded else { return }
        let isLong = intent.needsSentence
        guard isLong || intent.abbreviated || intent.syllables.count >= 2 else { return }
        let preeditSnapshot = snap.preedit
        guard fmRequestedPreedit != preeditSnapshot else { return }
        fmRequestedPreedit = preeditSnapshot
        fmGeneration &+= 1
        let generation = fmGeneration
        let texts = snap.candidates.map(\.text)
        fmTask?.cancel()
        fmTask = Task { [weak self] in
            // 端侧模型整句实测 1-3s：150ms 去抖会在连续打字时排出一串很快过期的请求，
            // 结果回来时又触发候选栏刷新，表现为“预测抖动”。长句 450ms 只对真正停顿出手；
            // 短词重排只输出一个序号(~0.3s)，250ms 即可出手。
            try? await Task.sleep(nanoseconds: isLong ? 450_000_000 : 250_000_000)
            guard !Task.isCancelled, let self else { return }
            let stillCurrent = await MainActor.run {
                self.ownsKeyboardInput && self.lastPreedit == preeditSnapshot && self.fmGeneration == generation
                    && PrivacyGuard.allowsCloudOrLLM(hostBundleID: self.client?.bundleIdentifier())
            }
            guard stillCurrent else { return }
            // 上文在真正出手时才抓(IMK 优先,AX 后台异步兜底):避免每次按键或主线程被 AX IPC 阻塞
            let context = await Self.contextBeforeCaretAsync(self.client)
            // 短词重排必须有上文:句首无语境时 LLM 纯靠语感瞎猜(实测准确率极差),不预测
            guard isLong || !context.isEmpty else { return }
            let sceneHint = SceneRouter.effectiveScene(for: hostID).fmHint
            let recommended: String?
            if isLong {
                // LLM 整句直出（云端→端侧 FM→nil 静默回退）：不再从 Rime 候选里挑，
                // 组句本身交给 Rime+八股文，LLM 只负责词典/语言模型覆盖不住的长句
                recommended = await FMReranker.shared.predictSentence(
                    context: context,
                    pinyin: preeditSnapshot.replacingOccurrences(of: " ", with: ""),
                    sceneHint: sceneHint)
            } else {
                // 短词重排：从当前页候选里选,结果必是已有候选(rime 兜底提交)
                if let best = await FMReranker.shared.rerank(
                    context: context,
                    pinyin: preeditSnapshot.replacingOccurrences(of: " ", with: ""),
                    candidates: texts,
                    sceneHint: sceneHint), texts.indices.contains(best) {
                    recommended = texts[best]
                } else {
                    recommended = nil
                }
            }
            guard let recommended, !recommended.isEmpty else { return }
            await MainActor.run {
                guard self.ownsKeyboardInput, !Task.isCancelled, self.lastPreedit == preeditSnapshot,
                      !self.barSelectionManual, !self.expanded, !self.nameMode, !self.namePeekMode, self.caretIsAtEnd,
                      self.fmGeneration == generation else { return }
                self.fmText = recommended
                if !self.barCandidates.contains(where: { $0.text == recommended }) {
                    self.rebuildBarCandidates(keepingFocus: true)
                }
                if self.expanded {
                    if !self.gridFlat.contains(where: { $0.text == recommended }) {
                        self.rebuildGrid()
                    } else {
                        self.renderGrid(refreshAnchor: false)
                    }
                } else {
                    self.renderBar(refreshAnchor: false)
                }
                DebugLog.log("AFM \(isLong ? "整句预测" : "短词重排") '\(recommended)' generation=\(generation)")
            }
        }
    }

    // MARK: - 文本上屏

    private func insertText(_ text: String) {
        lastMarkedText = ""
        lastMarkedCaret = -1
        lastMarkedSelStart = -1
        lastMarkedSelEnd = -1
        lastMarkedAllSelected = false
        preeditAllSelected = false
        client?.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        // 个人搭配记忆:prev 词 = 提交文本最后 ≤2 个 CJK 字符(纯标点/拉丁提交不更新)
        let cjk = text.filter { c in
            c.unicodeScalars.allSatisfy { (0x4E00...0x9FFF).contains($0.value) } && !c.unicodeScalars.isEmpty
        }
        lastCommittedToken = cjk.isEmpty ? "" : String(cjk.suffix(2))
    }

    // MARK: - 光标矩形 / 语境

    private static var firstRectBiasByClient: [String: CGFloat] = [:]

    private static func recordFirstRectBias(_ ratio: CGFloat, for clientKey: String) {
        guard !clientKey.isEmpty else { return }
        if firstRectBiasByClient.count >= 64, firstRectBiasByClient[clientKey] == nil {
            firstRectBiasByClient.removeAll()
        }
        firstRectBiasByClient[clientKey] = ratio
    }

    static func caretRect(_ client: Any?, allowFallbacks: Bool = false) -> NSRect {
        guard let textInput = client as? IMKTextInput else { return .null }
        // 组词串的真实位置优先:marked range 的起点才是光标所在——字符 0 是文本开头,
        // 在光标不在文首的宿主(ZCode 编曲器等)会拿到十万八千里外的矩形(候选条飞到右边即此)。
        // 两者同在一行时取 firstRect(字形紧贴;attributes 的 line box 行高含留白,条会浮高一截);
        // 两者不在同一行 = 宿主把 firstRect 报偏了一整行(ZCode 编曲器始终高一行:firstRect y=160
        // 而 line box y=142 / 86 对 65,按 firstRect 放置条顶就压住真实文字行——「挡输入框」皆此),
        // 且 marked > 0 时该宿主对 lineBox 返回零矩形:按 clientID 校准 index 0 的偏差并纠偏。
        let clientKey = anchorClientID(for: textInput)
        let marked = textInput.markedRange()
        if marked.location != NSNotFound {
            var markedRect = NSRect.null
            _ = textInput.attributes(forCharacterIndex: marked.location, lineHeightRectangle: &markedRect)
            if !CandidateWindowController.isValidCaret(markedRect), marked.location > 0 {
                // 行尾(index == 文本长度)有的宿主不给行框,退一格取同一行的
                var previous = NSRect.null
                _ = textInput.attributes(forCharacterIndex: marked.location - 1, lineHeightRectangle: &previous)
                if CandidateWindowController.isValidCaret(previous) { markedRect = previous }
            }
            let markedFirst = textInput.firstRect(
                forCharacterRange: NSRange(location: marked.location, length: 0), actualRange: nil)
            DebugLog.log("caret marked=\(marked.location) firstRect=\(markedFirst) lineBox=\(markedRect)")
            if CandidateWindowController.isValidCaret(markedFirst) {
                if CandidateWindowController.isValidCaret(markedRect) {
                    if let ratio = CandidateWindowController.firstRectVerticalBiasRatio(
                        firstRect: markedFirst, lineBox: markedRect) {
                        recordFirstRectBias(ratio, for: clientKey)
                    }
                    if !CandidateWindowController.onSameLine(markedFirst, markedRect) {
                        return NSRect(x: markedFirst.minX, y: markedRect.minY,
                                      width: markedRect.width, height: markedRect.height)
                    }
                    return markedFirst
                }
                var line0 = NSRect.null
                _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &line0)
                if let resolved = CandidateWindowController.resolveBiasedMarkedFirst(
                    markedFirst: markedFirst, line0: line0) {
                    recordFirstRectBias(resolved.ratio, for: clientKey)
                    DebugLog.log("caret markedFirst 按 line0 纠偏 ratio=\(String(format: "%.2f", resolved.ratio)) y=\(String(format: "%.1f", markedFirst.minY))→\(String(format: "%.1f", resolved.corrected.minY))")
                    return resolved.corrected
                }
                if firstRectBiasByClient[clientKey] == nil {
                    let first0 = textInput.firstRect(
                        forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
                    if let ratio = CandidateWindowController.firstRectVerticalBiasRatio(
                        firstRect: first0, lineBox: line0) {
                        recordFirstRectBias(ratio, for: clientKey)
                    }
                }
                if let ratio = firstRectBiasByClient[clientKey], ratio != 0 {
                    let corrected = CandidateWindowController.applyingVerticalBias(markedFirst, ratio: ratio)
                    if CandidateWindowController.isValidCaret(corrected) {
                        DebugLog.log("caret firstRect 纠偏 ratio=\(String(format: "%.2f", ratio)) y=\(String(format: "%.1f", markedFirst.minY))→\(String(format: "%.1f", corrected.minY))")
                        return corrected
                    }
                }
                return markedFirst
            }
            if CandidateWindowController.isValidCaret(markedRect) {
                return markedRect
            }
        }
        var rect = NSRect.null
        _ = textInput.attributes(forCharacterIndex: 0, lineHeightRectangle: &rect)
        if CandidateWindowController.isValidCaret(rect) {
            return rect
        }
        guard allowFallbacks else { return rect }

        let selected = textInput.selectedRange()
        var candidateLocs: [Int] = []
        if marked.location != NSNotFound { candidateLocs.append(marked.location) }
        if selected.location != NSNotFound, !candidateLocs.contains(selected.location) {
            candidateLocs.append(selected.location)
        }
        for loc in candidateLocs {
            let first = textInput.firstRect(forCharacterRange: NSRange(location: loc, length: 0), actualRange: nil)
            if CandidateWindowController.isValidCaret(first) {
                return first
            }
        }
        let axRect = axCaretRect()
        if CandidateWindowController.isValidCaret(axRect) {
            return axRect
        }
        return rect
    }

    private static func axCaretRect() -> NSRect {
        guard AXIsProcessTrusted(), !PrivacyGuard.isSecureInputActive() else { return .null }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.08)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focusedRef = focused,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return .null }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.08)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rawRange = rangeRef,
              CFGetTypeID(rawRange) == AXValueGetTypeID() else { return .null }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rawRange,
            &boundsRef
        ) == .success,
              let rawBounds = boundsRef,
              CFGetTypeID(rawBounds) == AXValueGetTypeID(),
              let rectType = AXValueType(rawValue: kAXValueCGRectType) else { return .null }
        let boundsValue = unsafeBitCast(rawBounds, to: AXValue.self)
        var cgRect = CGRect.zero
        guard AXValueGetType(boundsValue) == rectType,
              AXValueGetValue(boundsValue, rectType, &cgRect) else { return .null }
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height ?? 0
        guard primaryHeight > 0 else { return .null }
        let appKitY = primaryHeight - cgRect.origin.y - cgRect.size.height
        return NSRect(x: cgRect.origin.x, y: appKitY, width: cgRect.size.width, height: cgRect.size.height)
    }

    static func imkContextBeforeCaret(_ client: Any?) -> String? {
        let hostBundleID = (client as? IMKTextInput)?.bundleIdentifier()
        guard PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else {
            DebugLog.log("上文跳过: 安全输入态或黑名单(\(hostBundleID ?? "-"))")
            return nil
        }
        guard let textInput = client as? IMKTextInput else { return nil }
        let selection = textInput.selectedRange()
        if selection.location != NSNotFound, selection.location > 0 {
            let start = max(0, selection.location - 60)
            if let sub = textInput.attributedSubstring(
                from: NSRange(location: start, length: selection.location - start)),
               !sub.string.isEmpty {
                DebugLog.log("上文[IMK] \(sub.string.suffix(60).count)字")
                return String(sub.string.suffix(60))
            }
        }
        return nil
    }

    static func contextBeforeCaretAsync(_ client: Any?) async -> String {
        let (allowed, imkText): (Bool, String?) = await MainActor.run {
            let hostBundleID = (client as? IMKTextInput)?.bundleIdentifier()
            guard PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else {
                DebugLog.log("上文跳过: 安全输入态或黑名单(\(hostBundleID ?? "-"))")
                return (false, nil)
            }
            return (true, imkContextBeforeCaret(client))
        }
        guard allowed else { return "" }
        if let imkText, !imkText.isEmpty { return imkText }
        if let ax = await Task.detached(priority: .utility, operation: { Self.axContextBeforeCaret() }).value,
           !ax.isEmpty {
            DebugLog.log("上文[AX] \(ax.count)字")
            return ax
        }
        DebugLog.log("上文[无]")
        return ""
    }

    /// 光标前 ≤60 字:IMK attributedSubstring 为主,拿不到(App 支持残缺/返回空)时
    /// 走辅助功能 AX 读焦点元素兜底;两条路都没有 → 空串(短词门控按句首处理,不猜)
    static func contextBeforeCaret(_ client: Any?) -> String {
        let hostBundleID = (client as? IMKTextInput)?.bundleIdentifier()
        guard PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else {
            DebugLog.log("上文跳过: 安全输入态或黑名单(\(hostBundleID ?? "-"))")
            return ""
        }
        if let imk = imkContextBeforeCaret(client), !imk.isEmpty {
            return imk
        }
        if let ax = axContextBeforeCaret(), !ax.isEmpty {
            DebugLog.log("上文[AX] \(ax.count)字")
            return ax
        }
        DebugLog.log("上文[无]")
        return ""
    }

    /// AX 兜底:系统级焦点元素 → 选中区(组词时=预编辑区,起点即组词前文末尾) + 仅取光标前 60 字
    /// 需在 系统设置 → 隐私与安全性 → 辅助功能 给 Liquid 授权;未授权静默返回 nil
    private static func axContextBeforeCaret() -> String? {
        guard AXIsProcessTrusted() else {
            if !axPermissionHinted {
                axPermissionHinted = true
                DebugLog.log("AX 未授权——辅助功能兜底不可用,请在系统设置给 Liquid 授权")
            }
            return nil
        }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.15)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focusedRef = focused,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.15)
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rawRange = rangeRef,
              CFGetTypeID(rawRange) == AXValueGetTypeID(),
              let rangeType = AXValueType(rawValue: kAXValueCFRangeType) else { return nil }
        let rangeValue = unsafeBitCast(rawRange, to: AXValue.self)
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetType(rangeValue) == rangeType,
              AXValueGetValue(rangeValue, rangeType, &range), range.location > 0 else { return nil }
        let start = max(0, range.location - 60)
        var sliceRange = CFRange(location: start, length: range.location - start)
        if let paramRange = AXValueCreate(rangeType, &sliceRange) {
            var sliceRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                kAXStringForRangeParameterizedAttribute as CFString,
                paramRange,
                &sliceRef
            ) == .success, let slice = sliceRef as? String, !slice.isEmpty {
                return slice
            }
        }
        // 参数化截取不支持时才回退全文,且严格限制 2 万字以内防止大文档 IPC 卡顿
        var countRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
              let n = countRef as? Int, n <= 20_000 else {
            return nil
        }
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let whole = valueRef as? String else { return nil }
        let ns = whole as NSString
        guard range.location <= ns.length else { return nil }
        return ns.substring(with: NSRange(location: start, length: range.location - start))
    }
    private static var axPermissionHinted = false
}
