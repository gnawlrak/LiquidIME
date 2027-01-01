import AppKit
import InputMethodKit
import IMECore
import RimeKit
import CRimeStd
import SwiftUI

/// 候选窗快照模式: 不启动 IMKServer,直接渲染一条假候选供 UI 对比截图
final class PreviewDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var controller: CandidateWindowController?
    var expanded = false
    private var sample = 0
    private var selectedCategory: GridCategory = .frequency
    private var checkedFooterSelections: [GridCategory] = []
    private var backdrop: NSPanel?
    private var previewScreen: NSScreen?

    func applicationDidFinishLaunching(_ notification: Notification) {
        expanded = CommandLine.arguments.contains("--expanded")
        if CommandLine.arguments.contains("--grouped") { selectedCategory = .radical }
        if CommandLine.arguments.contains("--dark") { NSApp.appearance = NSAppearance(named: .darkAqua) }
        if CommandLine.arguments.contains("--light") { NSApp.appearance = NSAppearance(named: .aqua) }
        let requestedScreen = ProcessInfo.processInfo.environment["LIQUID_PREVIEW_SCREEN"]
        if requestedScreen != nil || CommandLine.arguments.contains("--stress") { openBackdrop() }
        if CommandLine.arguments.contains("--check-footer"), previewScreen == nil {
            DebugLog.error("footer check: set LIQUID_PREVIEW_SCREEN to an available preview display"); exit(1)
        }
        if requestedScreen != nil && previewScreen == nil { NSApp.terminate(nil); return }
        showPreview()
        if CommandLine.arguments.contains("--check-footer"), previewScreen != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.checkFooter() }
        } else if CommandLine.arguments.contains("--stress") {
            runMotionDemo()
            if CommandLine.arguments.contains("--flicker-backdrop") { runBackdropFlicker() }
        } else if CommandLine.arguments.contains("--demo") {
            Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
                self?.expanded.toggle()
                self?.showPreview()
            }
        }
        if requestedScreen == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { exit(0) }
        }
    }

    private func openBackdrop() {
        let preferred = ProcessInfo.processInfo.environment["LIQUID_PREVIEW_SCREEN"]
        NSLog("preview screens: %@ preferred=%@",
              NSScreen.screens.map { "\($0.localizedName)@\(NSStringFromRect($0.frame))" }.joined(separator: " | "),
              preferred ?? "-")
        guard let screen = NSScreen.screens.first(where: { screen in
            if let preferred {
                return screen.localizedName == preferred
                    || screen.localizedName.hasPrefix(preferred + " ")
            }
            return screen.localizedName.hasPrefix("Agent Screen")
        }) else { return }
        let backdrop = NSPanel(contentRect: screen.visibleFrame.insetBy(dx: 30, dy: 30),
                               styleMask: [.titled, .closable, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        backdrop.title = "Liquid 候选窗预览"
        backdrop.backgroundColor = .windowBackgroundColor
        backdrop.hidesOnDeactivate = false
        backdrop.level = .floating
        backdrop.delegate = self
        previewScreen = screen
        backdrop.setFrame(screen.visibleFrame.insetBy(dx: 30, dy: 30), display: true)
        self.backdrop = backdrop
        backdrop.orderFront(nil)
        DispatchQueue.main.async {
            backdrop.setFrame(screen.visibleFrame.insetBy(dx: 30, dy: 30), display: true)
        }
    }

    func windowDidMove(_ notification: Notification) {
        showPreview()
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.terminate(nil)
    }

    private func checkFooter() {
        guard let panel = NSApp.windows.first(where: {
            $0.isVisible && $0.level == .popUpMenu && $0.screen == previewScreen
        }), expanded else { DebugLog.error("footer check: no expanded preview panel"); exit(1) }
        guard !panel.isKeyWindow else { DebugLog.error("footer check: panel already has keyboard focus"); exit(1) }
        func categoryControl(in view: NSView?) -> CategoryTrackingControl? {
            guard let view else { return nil }
            if let control = view as? CategoryTrackingControl { return control }
            return view.subviews.lazy.compactMap { categoryControl(in: $0) }.first
        }
        let focusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                                   object: panel, queue: .main) { _ in
            DebugLog.error("footer check: category tracking took keyboard focus"); exit(1)
        }
        let initial = selectedCategory
        let startingFraction = (CGFloat(GridCategory.allCases.firstIndex(of: initial) ?? 0) + 0.5)
            / CGFloat(GridCategory.allCases.count)
        typealias Step = (type: NSEvent.EventType, fraction: CGFloat, offsetY: CGFloat, expected: GridCategory, hold: TimeInterval)
        var steps: [Step] = [(.leftMouseDown, startingFraction, 0, initial, 0.55)]
        for position in 1...30 {
            let fraction = startingFraction + (0.9 - startingFraction) * CGFloat(position) / 30
            steps.append((.leftMouseDragged, fraction, 0, initial, 0.05))
        }
        steps += [
            (.leftMouseUp, 0.9, 0, initial, 0.45),
            (.leftMouseDown, 0.1, 0, .decompose, 0.35), (.leftMouseUp, 0.1, 0, .decompose, 0.45),
            (.leftMouseDown, 0.1, 0, .frequency, 0.35), (.leftMouseDragged, 0.7, 0, .frequency, 0.35),
            (.leftMouseDragged, 0.7, 30, .frequency, 0.35), (.leftMouseUp, 0.7, 30, .frequency, 0.35)
        ]
        var delay: TimeInterval = 0.05
        for (index, step) in steps.enumerated() {
            let timer = Timer(timeInterval: delay, repeats: false) { _ in
                MainActor.assumeIsolated {
                    let previousDrag = index > 0 && steps[index - 1].type != .leftMouseUp ? steps[index - 1].fraction : nil
                    guard let control = categoryControl(in: panel.contentView), control.hasExpectedIndicator(duringDragAt: previousDrag) else {
                        DebugLog.error("footer check: missing or misplaced indicator at step \(index)"); exit(1)
                    }
                    let (type, fraction, offsetY, expected, _) = step
                    guard self.selectedCategory == expected else {
                        DebugLog.error("footer check step \(index): expected \(expected), got \(self.selectedCategory)"); exit(1)
                    }
                    let point = control.convert(NSPoint(x: control.bounds.minX + fraction * control.bounds.width,
                                                        y: control.bounds.midY + offsetY), to: nil)
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                        context: nil, eventNumber: index + 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { exit(1) }
                    NSApp.postEvent(event, atStart: false)
                }
            }
            RunLoop.main.add(timer, forMode: .default)
            RunLoop.main.add(timer, forMode: .eventTracking)
            delay += step.hold
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            NotificationCenter.default.removeObserver(focusObserver)
            guard self.selectedCategory == .frequency, self.checkedFooterSelections == [.decompose, .frequency] else {
                DebugLog.error("footer check: unexpected commits \(self.checkedFooterSelections)"); exit(1)
            }
            DebugLog.log("footer check: indicator, drag, tap, cancel, single commits and non-key panel passed")
            NSApp.terminate(nil)
        }
    }

    private func runMotionDemo() {
        for delay in [2.0, 3.0, 3.09, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                expanded.toggle()
                showPreview()
            }
        }
        for update in 1...24 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5 + Double(update) / 24) { [weak self] in
                self?.sample = update
                self?.showPreview()
            }
        }
    }

    /// 幽灵网格回归检查(配合 --stress):压测结束、候选条收起静止后,让候选窗背后的背景
    /// 以 ~8Hz 反复变色,逼窗口服务端不断重新合成玻璃背面——静止态若还挂着旧展开内容的服务端缓存,会被甩上屏
    private func runBackdropFlicker() {
        for tick in 0..<40 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6.5 + Double(tick) * 0.12) { [weak self] in
                self?.backdrop?.backgroundColor = tick % 2 == 0 ? .red : .windowBackgroundColor
            }
        }
    }

    private func showPreview() {
        let grouped = CommandLine.arguments.contains("--grouped") && selectedCategory == .radical
        let selectCategory: (GridCategory) -> Void = { [weak self] category in
            if CommandLine.arguments.contains("--check-footer") { self?.checkedFooterSelections.append(category) }
            self?.selectedCategory = category
            self?.showPreview()
        }
        let frame = previewScreen?.visibleFrame
            ?? backdrop?.frame
            ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let caretY = CommandLine.arguments.contains("--upward") ? frame.minY + 42 : frame.midY
        let caret = NSRect(x: frame.minX + 110, y: caretY, width: 0, height: 16)
        let c = controller ?? CandidateWindowController()
        controller = c
        if grouped {
            let groups: [(String, [String])] = [
                ("亻", ["伤势", "伤神", "伤", "伸手", "伸缩", "似是", "俗世", "傻傻", "傻事", "僧"]),
                ("人", ["佘山"]),
                ("讠", ["设施", "诉说", "诉讼", "试试", "试水", "试射", "诗书", "诗社", "说是", "说说", "说"]),
                ("辶", ["送上", "适时", "送", "述说", "送水", "送伞", "送送", "送书"])
            ]
            var items: [CandidateItem] = []
            var index = 0
            for (label, texts) in groups {
                for (i, text) in texts.enumerated() {
                    items.append(CandidateItem(index: index, text: text, isAI: false,
                                               groupLabel: i == 0 ? label : nil))
                    index += 1
                }
            }
            c.show(barItems: Array(items.prefix(5)), barSelectedIndex: 0,
                   gridItems: Array(items.dropFirst(5)), gridSelectedIndex: 0,
                   expanded: true,
                   droplet: CandidateDropletModel.shared,
                   caretRect: caret,
                   selectedCategory: selectedCategory, gridGrouped: true,
                   onSelectCategory: selectCategory,
                   onSelectBar: { _ in },
                   onSelectGrid: { _ in },
                   onToggleExpand: {})
            return
        }
        let texts = ["你好", "液态玻璃", "候选词", "今天天气真不错", "原生", "输入法", "雾凇拼音", "世界"]
        let barItems = (0..<8).map { index in
            CandidateItem(index: index, text: texts[(index + sample) % texts.count], isAI: sample % 2 == 1 && index == 3)
        }
        // 与真实引擎同一契约:网格首行 = 候选条那一行(词频网格首行按候选条排法,展开前后词不换位)
        let gridTexts = texts + ["空气", "苹果", "应用", "可以", "测试", "候选", "词频", "水滴"]
        let gridItems = (0..<30).map { index in
            CandidateItem(index: index, text: gridTexts[index % gridTexts.count], isAI: false)
        }
        c.show(barItems: barItems, barSelectedIndex: 0,
               gridItems: gridItems, gridSelectedIndex: expanded ? 0 : -1,
               expanded: expanded,
               droplet: CandidateDropletModel.shared,
               caretRect: caret,
               selectedCategory: selectedCategory,
               // 与 InputController.renderGrid 同理:首行按候选条排法未接线(gridBarFirstRow),展开态各行统一等宽
               barFirstRowCount: InputController.gridBarFirstRow
                   ? CandidateFlowLayout.barRowCount(
                       texts: barItems.map(\.text), fontSize: UserPrefs.candidateFontSize,
                       contentWidth: CandidatePanelLayout.preferredWidth - 2 * CandidatePanelLayout.insetH)
                   : 0,
               onSelectCategory: selectCategory,
               onSelectBar: { _ in },
               onSelectGrid: { _ in },
               onToggleExpand: { [weak self] in
                   self?.expanded.toggle()
                   self?.showPreview()
               })
    }
}

// CLI 安装器模式(参考 squirrel --register-input-source 等)
let cliArgs = CommandLine.arguments
if cliArgs.dropFirst().first == "--voice-selftest" {
    do {
        try VoiceSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--trending-selftest" {
    do {
        try TrendingHotwordsSelfTest.runOffline()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--trending-fetch-test" {
    do {
        try TrendingHotwordsSelfTest.runLiveFetch()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--render-voice-hud" {
    let outPath = cliArgs.dropFirst(2).first ?? "/tmp/liquid-voice-hud.png"
    let ok = MainActor.assumeIsolated { VoiceHUDWindowController.renderPreviewPNG(to: outPath) }
    if ok {
        print("rendered \(outPath)")
        exit(0)
    } else {
        fputs("FAIL: render-voice-hud\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--render-onboarding" {
    let outPath = cliArgs.dropFirst(2).first ?? "/tmp/liquid-onboarding.png"
    let ok = MainActor.assumeIsolated { PermissionOnboardingWindowController.renderPreviewPNG(to: outPath) }
    if ok {
        print("rendered \(outPath)")
        exit(0)
    } else {
        fputs("FAIL: render-onboarding\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--render-personalization" {
    let outPath = cliArgs.dropFirst(2).first ?? "/tmp/liquid-personalization.png"
    let ok = MainActor.assumeIsolated { PersonalizationTabView.renderPreviewPNG(to: outPath) }
    if ok {
        print("rendered \(outPath)")
        exit(0)
    } else {
        fputs("FAIL: render-personalization\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--probe-f5" {
    VoiceTriggerMonitor.runF5Probe(seconds: 5)
    exit(0)
}
if cliArgs.dropFirst().first == "--privacy-selftest" {
    do {
        try PrivacyAndFeatureSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--preference-selftest" {
    do {
        try PreferenceSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--decoder-selftest" {
    do {
        try DecoderSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
#if !LIQUID_RELEASE
if cliArgs.dropFirst().first == "--ime-bench" {
    guard cliArgs.count >= 3 else {
        fputs("usage: LiquidInput --ime-bench <cases.tsv> [--out <report.tsv>]\n", stderr)
        exit(2)
    }
    do {
        let output = cliArgs.firstIndex(of: "--out").flatMap { index in
            cliArgs.indices.contains(index + 1) ? cliArgs[index + 1] : nil
        }
        try IMEBench.run(casesPath: cliArgs[2], outputPath: output)
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
#endif
if cliArgs.dropFirst().first == "--decode-query" {
    let queries = cliArgs.dropFirst(2)
    for query in queries {
        let started = Date()
        let result = PinyinDecoder.shared.alternatives(
            input: query, context: "", existing: [], useModel: true)
        let elapsed = -started.timeIntervalSinceNow * 1000
        print("\(query) [\(String(format: "%.1f", elapsed))ms]: \(result.joined(separator: " | "))")
    }
    exit(0)
}
#if !LIQUID_RELEASE
if cliArgs.dropFirst().first == "--rank-selftest" {
    do {
        try RankerSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}
if cliArgs.dropFirst().first == "--promo-demo" {
    PromoLiveDemo.run()
    exit(0)
}
#endif
if cliArgs.dropFirst().first == "--overlay-selftest" {
    let status: Int32
    do {
        try autoreleasepool { try OverlayInputSelfTest.run() }
        status = 0
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        status = 1
    }
    RimeEngine.shared.waitForPendingOperations()
    exit(status)
}
if cliArgs.dropFirst().first == "--learning-selftest" {
    do {
        try LearningSelfTest.run()
        exit(0)
    } catch {
        fputs("FAIL: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

if cliArgs.count > 1, cliArgs[1] == "--math-symbols" {
    let queries = cliArgs.count > 2 ? cliArgs.dropFirst(2) : ["", "alpha", "sum", "le", "in", "A"]
    for query in queries {
        let list = MathSymbols.matches(for: query)
            .map { "\($0.symbol)(\($0.alias))" }.joined(separator: " ")
        print("\\\(query): \(list)")
    }
    exit(0)
}

if cliArgs.count > 1, cliArgs[1] == "--gbrain-names" {
    let people = GbrianSync.debugFetchPeople()
    print("gbrain people \(people.count)")
    for person in people.prefix(20) {
        print("\(person.display)  full=\(person.fullKeys.prefix(3).joined(separator: ",")) initials=\(person.initials.joined(separator: ","))")
    }
    exit(0)
}

if cliArgs.count > 2, cliArgs[1] == "--gbrain-match" {
    let input = cliArgs[2]
    let people = GbrianSync.debugFetchPeople()
    let matches = GbrianSync.debugMatches(input, people: people)
    print("gbrain people \(people.count) input=\(input)")
    for match in matches {
        print("\(match.display)  score=\(match.score) key=\(match.key)")
    }
    exit(0)
}

if cliArgs.count > 1, cliArgs[1] == "--gbrain-sync" {
    GbrianSync.shared.syncNow { message in
        print("\(message) names=\(GbrianSync.shared.nameCount) localHabits=\(PersonalRanking.shared.entryCount)")
        exit(0)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(60))
    print("gbrain 同步超时 names=\(GbrianSync.shared.nameCount) localHabits=\(PersonalRanking.shared.entryCount)")
    exit(1)
}

func rimeKeycodes(for text: String) -> [UInt16] {
    text.map { ch -> UInt16 in
        switch ch {
        case "a": return 0; case "b": return 11; case "c": return 8; case "d": return 2
        case "e": return 14; case "f": return 3; case "g": return 5; case "h": return 4
        case "i": return 34; case "j": return 38; case "k": return 40; case "l": return 37
        case "m": return 46; case "n": return 45; case "o": return 31; case "p": return 35
        case "q": return 12; case "r": return 15; case "s": return 1; case "t": return 17
        case "u": return 32; case "v": return 9; case "w": return 13; case "x": return 7
        case "y": return 16; case "z": return 6
        default: return 49
        }
    }
}
if cliArgs.count > 1, cliArgs[1] == "--rime-test" {
    RimeEngine.shared.prepareAndWait()
    print("rime ready=\(RimeEngine.shared.isReady)")
    guard RimeEngine.shared.isReady else { exit(1) }
    let session = RimeEngine.shared.createSession()
    for ch in "nihao" {
        _ = RimeEngine.shared.step(session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
    }
    if let snap = RimeEngine.shared.snapshot(session) {
        print("preedit=\(snap.preedit) composing=\(snap.isComposing) count=\(snap.candidates.count)")
        print(snap.candidates.prefix(10).map(\.text).joined(separator: " | "))
    }
    exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--rime-backslash" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    let code = SquirrelKeycode.osxKeycodeToRime(
        keycode: 42, keychar: "\\", shift: false, caps: false)
    let step = RimeEngine.shared.step(session, keyCode: Int32(code), mask: 0)
    print("commit='\(step.commit ?? "-")' handled=\(step.handled)")
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--rime-query" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        let codes = rimeKeycodes(for: word)
        for (index, ch) in word.enumerated() {
            let code = SquirrelKeycode.osxKeycodeToRime(
                keycode: codes[min(index, codes.count - 1)], keychar: ch,
                shift: false, caps: false)
            _ = RimeEngine.shared.step(session, keyCode: Int32(code), mask: 0)
        }
        let snap = RimeEngine.shared.snapshot(session)
        let list = snap?.candidates.prefix(6).map { $0.text }.joined(separator: " | ") ?? "-"
        print("\(word): \(list)")
    }
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--rime-pages" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        let codes = rimeKeycodes(for: word)
        for (index, ch) in word.enumerated() {
            let code = SquirrelKeycode.osxKeycodeToRime(
                keycode: codes[min(index, codes.count - 1)], keychar: ch,
                shift: false, caps: false)
            _ = RimeEngine.shared.step(session, keyCode: Int32(code), mask: 0)
        }
        let (flat, _) = RimeEngine.shared.collectCandidates(session, maxPages: 6)
        let raw = RimeEngine.shared.getInput(session) ?? "-"
        let preedit = RimeEngine.shared.snapshot(session)?.preedit ?? "-"
        print("\(word) raw='\(raw)' preedit='\(preedit)' [\(flat.count)]: " + flat.map(\.text).joined(separator: " | "))
    }
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 2,
   cliArgs[1] == "--rime-prefixes" || cliArgs[1] == "--rime-suffixes" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        let codes = rimeKeycodes(for: word)
        for (index, ch) in word.enumerated() {
            let code = SquirrelKeycode.osxKeycodeToRime(
                keycode: codes[min(index, codes.count - 1)], keychar: ch,
                shift: false, caps: false)
            _ = RimeEngine.shared.step(session, keyCode: Int32(code), mask: 0)
        }
        guard let snap = RimeEngine.shared.snapshot(session) else { continue }
        let syllables = snap.preedit.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let auxiliary = RimeEngine.shared.createSession()
        guard auxiliary != 0 else { continue }
        let found = InputController.lookupPrefixCandidates(
            session: auxiliary, syllables: syllables,
            existing: Set(snap.candidates.map(\.text)),
            full: snap.candidates.first?.text ?? "")
        RimeEngine.shared.destroySession(auxiliary)
        print("\(word) syllables=\(syllables)")
        print("\(word): " + found.map {
            "\($0.display)[consume=\($0.consumeSyllables)]"
        }.joined(separator: " | "))
    }
    fflush(stdout)
    _exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--fm-rerank" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        for ch in word {
            _ = RimeEngine.shared.step(
                session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
        }
        let (flat, _) = RimeEngine.shared.collectCandidates(session, maxPages: 6)
        var seen = Set<String>()
        let candidates = flat.map(\.text).filter {
            seen.insert($0).inserted && !CharMetaStore.isEmoji($0)
        }
        print("\(word): candidates=\(candidates.count) first=\(candidates.prefix(10).joined(separator: "/"))")
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            let best = await FMReranker.shared.rerank(
                context: "", pinyin: word, candidates: candidates)
            if let best, candidates.indices.contains(best) {
                print("\(word): FM -> \(candidates[best]) idx=\(best)")
            } else {
                print("\(word): FM -> nil")
            }
            semaphore.signal()
        }
        semaphore.wait()
    }
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--fm-sentence" {
    for word in cliArgs.dropFirst(2) {
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            let sentence = await FMReranker.shared.predictSentence(
                context: "", pinyin: word)
            print("\(word): FM sentence -> \(sentence ?? "nil")")
            semaphore.signal()
        }
        semaphore.wait()
    }
    exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--cloud-info" {
    print("bundle=\(Bundle.main.bundleIdentifier ?? "?")")
    print("enabled=\(ModelPrefs.cloudEnabled)")
    print("format=\(ModelPrefs.cloudFormat)")
    print("base=\(ModelPrefs.cloudBaseURL)")
    print("model=\(ModelPrefs.cloudModel)")
    print("apiKeyLength=\(ModelPrefs.cloudAPIKey.count)")
    print("configured=\(CloudProviderModel.configured() != nil)")
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--rime-partial" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    let word = cliArgs[2]
    let target = cliArgs.count > 3 ? cliArgs[3] : "多"
    for ch in word {
        _ = RimeEngine.shared.step(
            session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
    }
    let (flat, currentPage) = RimeEngine.shared.collectCandidates(session, maxPages: 6)
    guard let chosen = flat.first(where: { $0.text == target }) else {
        print("target not found; first=\(flat.prefix(12).map(\.text).joined(separator: "/"))")
        exit(1)
    }
    print("before: preedit='\(RimeEngine.shared.snapshot(session)?.preedit ?? "-")' target page=\(chosen.page) idx=\(chosen.indexInPage)")
    let step = RimeEngine.shared.selectAt(
        session, page: chosen.page, indexInPage: chosen.indexInPage, currentPage: currentPage)
    print("after select: commit='\(step.commit ?? "-")' preedit='\(step.snapshot?.preedit ?? "-")' handled=\(step.handled)")
    for ch in "zhen" {
        _ = RimeEngine.shared.step(
            session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
    }
    let snap = RimeEngine.shared.snapshot(session)
    print("after more: preedit='\(snap?.preedit ?? "-")' candidates=\(snap?.candidates.map(\.text).joined(separator: "|") ?? "-")")
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--rime-mixed" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        for ch in word {
            _ = RimeEngine.shared.step(
                session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
        }
        guard let snap = RimeEngine.shared.snapshot(session) else { continue }
        let raw = RimeEngine.shared.getInput(session) ?? word
        let found = InputController.lookupMixedCandidates(
            session: session, raw: raw,
            existing: Set(snap.candidates.map(\.text)),
            full: snap.candidates.first?.text ?? "")
        print("\(word): " + found.joined(separator: " | "))
    }
    fflush(stdout)
    _exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--rime-suffix-dump" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    for word in cliArgs.dropFirst(2) {
        RimeEngine.shared.clear(session)
        for ch in word {
            _ = RimeEngine.shared.step(session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
        }
        guard let full = RimeEngine.shared.snapshot(session) else { continue }
        let syllables = full.preedit.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let longest = min(5, max(1, syllables.count - 1))
        for length in stride(from: longest, through: 1, by: -1) {
            let suffix = syllables.suffix(length).joined()
            RimeEngine.shared.clear(session)
            for ch in suffix {
                _ = RimeEngine.shared.step(session, keyCode: Int32(ch.unicodeScalars.first!.value), mask: 0)
            }
            let list = RimeEngine.shared.snapshot(session)?.candidates.prefix(5)
                .map { "\($0.text)[\($0.comment ?? "-")]" }.joined(separator: " | ") ?? "-"
            print("\(word) \(suffix): \(list)")
        }
    }
    fflush(stdout)
    _exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--grid-selftest" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else { print("rime not ready"); exit(1) }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else { print("no session"); exit(1) }
    let word = "nihao"
    let codes = rimeKeycodes(for: word)
    for (index, ch) in word.enumerated() {
        let code = SquirrelKeycode.osxKeycodeToRime(
            keycode: codes[min(index, codes.count - 1)], keychar: ch,
            shift: false, caps: false)
        _ = RimeEngine.shared.step(session, keyCode: Int32(code), mask: 0)
    }
    let (flat, _) = RimeEngine.shared.collectCandidates(session, maxPages: 6)
    let store = CharMetaStore.shared
    print("meta count=\(store.count) grid=\(flat.count)")
    for category: GridCategory in [.frequency, .radical, .stroke, .emoji, .decompose] {
        var rows: [(String, String)] = []
        for c in flat {
            let meta = store.meta(for: c.text)
            switch category {
            case .frequency:
                rows.append((c.text, ""))
            case .radical:
                if let label = store.radicalLabel(meta?.radical) {
                    rows.append((c.text, label))
                }
            case .stroke:
                if let s = meta?.strokes {
                    rows.append((c.text, "\(s)画"))
                }
            case .emoji:
                if store.isEmoji(c.text) { rows.append((c.text, "")) }
            case .decompose:
                if let d = meta?.decomp { rows.append((c.text, d)) }
            }
        }
        let preview = rows.prefix(8).map { $0.1.isEmpty ? $0.0 : "\($0.0)(\($0.1))" }.joined(separator: " | ")
        print("\(category.title)[\(rows.count)]: \(preview)")
    }
    var radicalOrder: [String] = []
    var radicalGroups: [String: [String]] = [:]
    var strokeGroups: [Int: [String]] = [:]
    for c in flat {
        let meta = store.meta(for: c.text)
        if let label = store.radicalGlyph(number: meta?.radicalNumber) ?? store.radicalLabel(meta?.radical) {
            if radicalGroups[label] == nil { radicalOrder.append(label) }
            radicalGroups[label, default: []].append(c.text)
        }
        if let s = meta?.strokes { strokeGroups[s, default: []].append(c.text) }
    }
    print("部首分组: " + radicalOrder.map { "\($0):\(radicalGroups[$0]!.joined(separator: "/"))" }.joined(separator: "  "))
    print("笔画分组: " + strokeGroups.keys.sorted().map { "\($0)画:\(strokeGroups[$0]!.joined(separator: "/"))" }.joined(separator: "  "))
    RimeEngine.shared.destroySession(session)
    exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--rime-selftest" {
    RimeEngine.shared.prepareAndWait()
    guard RimeEngine.shared.isReady else {
        print("FAIL: rime not ready")
        exit(1)
    }
    let session = RimeEngine.shared.createSession()
    guard session != 0 else {
        print("FAIL: no session")
        exit(1)
    }

    func send(_ char: Character, keyCode: UInt16, shift: Bool = false) -> RimeStep {
        let code = SquirrelKeycode.osxKeycodeToRime(
            keycode: keyCode, keychar: char, shift: shift, caps: false)
        return RimeEngine.shared.step(session, keyCode: Int32(code), mask: shift ? Int32(kShiftMask.rawValue) : 0)
    }
    func type(_ text: String, codes: [UInt16]) {
        for (i, ch) in text.enumerated() {
            _ = send(ch, keyCode: codes[min(i, codes.count - 1)], shift: ch.isUppercase)
        }
    }
    func dump(_ label: String, _ step: RimeStep) {
        let texts = step.snapshot?.candidates.prefix(5).map { $0.text }.joined(separator: " | ") ?? "-"
        print("\(label): commit=\(step.commit ?? "-") preedit='\(step.snapshot?.preedit ?? "-")' handled=\(step.handled) cand=[\(texts)]")
    }

    type("nihao", codes: [45, 34, 4, 0, 31])
    dump("type nihao", RimeStep(commit: nil, snapshot: RimeEngine.shared.snapshot(session)))
    let caretEnd = RimeEngine.shared.getCaretPosition(session)
    RimeEngine.shared.setCaretPosition(session, 0)
    print("caret left: \(caretEnd) → \(RimeEngine.shared.snapshot(session)?.cursorPosition ?? -1)")
    RimeEngine.shared.setCaretPosition(session, 3)
    print("caret mid: 0 → \(RimeEngine.shared.snapshot(session)?.cursorPosition ?? -1)")
    RimeEngine.shared.setCaretPosition(session, caretEnd)
    print("caret restore: → \(RimeEngine.shared.snapshot(session)?.cursorPosition ?? -1)")
    let (flat, currentPage) = RimeEngine.shared.collectCandidates(session, maxPages: 6)
    print("grid collect: \(flat.count) items currentPage=\(currentPage) first=\(flat.first?.text ?? "-") last=\(flat.last?.text ?? "-")")
    let selected = RimeEngine.shared.select(session, index: 0)
    print("select first: commit=\(selected.commit ?? "-")")

    type("nihao", codes: [45, 34, 4, 0, 31])
    dump("retype nihao", RimeStep(commit: nil, snapshot: RimeEngine.shared.snapshot(session)))
    let backspace = RimeEngine.shared.step(session, keyCode: Int32(XK_BackSpace), mask: 0)
    dump("backspace", backspace)

    type("o", codes: [31])
    let commaCode = SquirrelKeycode.osxKeycodeToRime(keycode: 43, keychar: ",", shift: false, caps: false)
    dump("comma", RimeEngine.shared.step(session, keyCode: Int32(commaCode), mask: 0))

    RimeEngine.shared.clear(session)
    let bangCode = SquirrelKeycode.osxKeycodeToRime(keycode: 18, keychar: "!", shift: true, caps: false)
    dump("shift+1", RimeEngine.shared.step(
        session, keyCode: Int32(bangCode), mask: Int32(kShiftMask.rawValue)))

    RimeEngine.shared.clear(session)
    let long = "jintiantianqizhenbucuo"
    let codes = Array(long).map { ch -> UInt16 in
        switch ch {
        case "a": return 0; case "b": return 11; case "c": return 8; case "d": return 2
        case "e": return 14; case "f": return 3; case "g": return 5; case "h": return 4
        case "i": return 34; case "j": return 38; case "k": return 40; case "l": return 37
        case "m": return 46; case "n": return 45; case "o": return 31; case "p": return 35
        case "q": return 12; case "r": return 15; case "s": return 1; case "t": return 17
        case "u": return 32; case "v": return 9; case "w": return 13; case "x": return 7
        case "y": return 16; case "z": return 6
        default: return 49
        }
    }
    type(long, codes: codes)
    dump("long sentence", RimeStep(commit: nil, snapshot: RimeEngine.shared.snapshot(session)))
    RimeEngine.shared.destroySession(session)
    print("selftest done")
    exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--preview" {
    let previewApp = NSApplication.shared
    previewApp.setActivationPolicy(.accessory)
    let previewDelegate = PreviewDelegate()
    previewApp.delegate = previewDelegate
    previewApp.run()
    exit(0)
}
if cliArgs.count > 1, cliArgs[1] == "--render-ui" {
    let expanded = cliArgs.contains("--expanded")
    let nameGrid = cliArgs.contains("--name-grid")
    let longMode = cliArgs.contains("--long")
    let outPath = cliArgs.last.flatMap { $0.hasSuffix(".png") ? $0 : nil }
        ?? "/tmp/liquid-candidate.png"
    var texts = ["你好", "世界", "液态玻璃", "原生", "输入法", "雾凇拼音",
                 "今天天气真不错", "明天", "晚安", "测试", "候选", "网格"]
    if longMode {
        texts[0] = "上沙发沙发上伏安法多发发声法守法的发大水的发案少"
    }
    let count = expanded ? 30 : 5
    let activeRow = 0
    let items = (0..<count).map { i -> CandidateItem in
        let label = expanded && (i / 6 == activeRow) ? (i % 6 + 1) : nil
        return CandidateItem(index: i, text: texts[i % texts.count], isAI: false, label: label)
    }
    let layout = CandidatePanelLayout(hasCategoryFooter: !nameGrid)
    let view = CandidateBarView(
        barItems: expanded ? [] : Array(items.prefix(5)),
        barSelectedIndex: expanded ? -1 : 0,
        gridItems: expanded ? items : [],
        gridSelectedIndex: expanded ? 0 : -1,
        expanded: expanded,
        layout: layout,
        droplet: CandidateDropletModel.shared,
        nameGrid: nameGrid,
        onSelectBar: { _ in },
        onSelectGrid: { _ in },
        onToggleExpand: {})
        .frame(width: layout.width, height: expanded ? layout.fullHeight : layout.compactHeight, alignment: .top)
        .clipped()
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor))
    let png: Data? = MainActor.assumeIsolated {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
    guard let png else {
        print("render failed")
        exit(1)
    }
    try png.write(to: URL(fileURLWithPath: outPath))
    print("rendered \(outPath)")
    exit(0)
}
if cliArgs.count > 2, cliArgs[1] == "--accent" {
    AccentStore.shared.update(bundleIdentifier: cliArgs[2])
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    let ns = NSColor(AccentStore.shared.color).usingColorSpace(.sRGB)
    let r = Int((ns?.redComponent ?? 0) * 255)
    let g = Int((ns?.greenComponent ?? 0) * 255)
    let b = Int((ns?.blueComponent ?? 0) * 255)
    print(String(format: "#%02X%02X%02X", r, g, b), "darkText=\(AccentStore.shared.usesDarkText)")
    exit(0)
}
if cliArgs.count > 1 {
    let code: Int32
    switch cliArgs[1] {
    case "--register-input-source", "--install": code = Installer.register()
    case "--enable-input-source": code = Installer.enable()
    case "--select-input-source": code = Installer.select()
    case "--setup": code = Installer.setup() // 单进程连续 register+enable+select,避开 cfprefsd 冲掉瞬态注册
    case "--ensure-enabled": code = Installer.ensureEnabled() // 幂等启用(pkg postinstall 用,已启用不碰活视图)
    case "--uninstall": code = { print(IMEInstaller.uninstall()); return 0 }()
    case "--quit": code = Installer.quitRunning()
    default:
        print("用法: AFMInput [--register-input-source|--enable-input-source|--ensure-enabled|--select-input-source|--setup|--uninstall|--quit]")
        code = 2
    }
    exit(code)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var server: IMKServer?
    func applicationWillTerminate(_ notification: Notification) {
        VoiceTriggerMonitor.shared.stop()
        QwenASRLocalClient.shared.shutdown()
        InputController.stopObservingInputSourceChanges()
        PersonalRanking.shared.flush()
    }
    /// 构建标记:日志里区分新旧进程(重装后防 launchd 复活旧二进制)
    static let buildTag = "20261210-glass-disclosure"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 幽灵副本自愈(必须先于 IMKServer 初始化——副本若用同一连接名起完整引擎,会劫持客户端
        // 的 IMK 连接,退出后连接断掉,表现为全局打不了字,kb32 时代 23:03 事故实锤):
        // 从非安装位置被点击启动时,同步清自己的 LaunchServices 注册后立即退出,不碰任何引擎设施
        let isDevBundle = Bundle.main.bundleIdentifier?.hasSuffix(".dev") ?? false
        let allowUninstalled = ProcessInfo.processInfo.environment["LIQUID_ALLOW_UNINSTALLED"] == "1"
        if !isDevBundle, !allowUninstalled, IMEInstaller.isBundleInstalled(),
           !IMEInstaller.installedURLs().contains(where: {
               $0.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path
           }) {
            DebugLog.log("幽灵副本启动(\(Bundle.main.bundleURL.path))→ 自清 LaunchServices 注册并退出(不初始化引擎)")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
            p.arguments = ["-u", Bundle.main.bundleURL.path]
            do { try p.run(); p.waitUntilExit() } catch { }
            exit(0)
        }
        let connName = (Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String) ?? "AFMInput_Connection"
        server = IMKServer(name: connName, bundleIdentifier: Bundle.main.bundleIdentifier)
        InputController.startObservingInputSourceChanges()
        InputController.ensureVoiceMonitorWired()
        if UserPrefs.voiceEnabled,
           UserPrefs.voiceASREngine.isQwen,
           QwenASRLocalClient.shared.isInstalled {
            QwenASRLocalClient.shared.ensureRunning(modelID: UserPrefs.voiceASREngine.rawValue)
        }
        if UserPrefs.trendingHotwordsEnabled {
            TrendingHotwordsStore.shared.refreshIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            let report = DependencyChecker.check()
            DebugLog.log("依赖自检: healthy=\(report.allHealthy)\n\(report.summaryText)")
            if !report.allHealthy,
               ProcessInfo.processInfo.environment["LIQUID_DISABLE_STARTUP_ALERT"] != "1" {
                DependencyChecker.showAlert()
            } else {
                PermissionOnboardingWindowController.shared.showIfNeededOnStartup()
            }
        }
        DispatchQueue.global(qos: .utility).async { _ = CharMetaStore.shared } // 预加载部首/笔画/拆字索引
        DebugLog.log("输入法启动 build=\(Self.buildTag): bundle=\(Bundle.main.bundleIdentifier ?? "?") connection=\(connName) debug=\(DebugLog.isDebug) 日志=\(DebugLog.logPath)")
        DebugLog.log("设置: 全角=\(UserPrefs.fullWidthPunct) FM=\(UserPrefs.fmEnhance) 字号=\(UserPrefs.candidateFontSize)(Rime 词频/模糊音由雾凇配置托管)")
        // 启用列表自愈:崩溃风暴曾把 Liquid 冲出 AppleEnabledInputSources(TIS 活视图仍显示已选中,
        // 持久层丢失,表现为菜单正确但按键永远不到引擎)。ensureEnabled 在已启用时不碰 TIS,只在丢失时补写
        let heal = IMEInstaller.ensureEnabled()
        DebugLog.log("启用列表自愈: \(heal.log.replacingOccurrences(of: "\n", with: " | "))")
        // 选中态自愈:引擎被杀时系统会回落到别的输入源,重启后自动切回 Liquid
        let sel = IMEInstaller.select()
        DebugLog.log("启动重选: \(sel.log.replacingOccurrences(of: "\n", with: " | "))")
        NSLog("[AFM] IMKServer 已启动 build=\(Self.buildTag) connection=%@ bundle=%@", connName, Bundle.main.bundleIdentifier ?? "?")
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.prohibited)
app.run()
