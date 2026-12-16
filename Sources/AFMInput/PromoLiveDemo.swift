import AppKit
import InputMethodKit
import QuartzCore
import RimeKit

enum PromoLiveDemo {
    private static let keyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31,
        "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46, " ": 49,
        "\n": 36, "\\": 42
    ]

    private final class StageView: NSView {
        private let gradient = CAGradientLayer()
        private let orbA = CAGradientLayer()
        private let orbB = CAGradientLayer()
        private let card = NSVisualEffectView()
        private let headerPill = NSView()
        private let headerLabel = NSTextField(labelWithString: "")
        private let textLabel = NSTextField(labelWithString: "")

        var committed = "" { didSet { updateText() } }
        var marked = "" { didSet { updateText() } }
        var darkMode = false { didSet { updateAppearance() } }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.masksToBounds = true

            gradient.startPoint = CGPoint(x: 0, y: 1)
            gradient.endPoint = CGPoint(x: 1, y: 0)
            layer?.addSublayer(gradient)

            for (orb, size, pos) in [
                (orbA, CGSize(width: 680, height: 680), CGPoint(x: 120, y: -80)),
                (orbB, CGSize(width: 640, height: 640), CGPoint(x: frameRect.width - 520, y: 40))
            ] {
                orb.type = .radial
                orb.frame = CGRect(origin: pos, size: size)
                orb.startPoint = CGPoint(x: 0.5, y: 0.5)
                orb.endPoint = CGPoint(x: 1, y: 1)
                layer?.addSublayer(orb)

                let anim = CABasicAnimation(keyPath: "position")
                anim.byValue = NSValue(point: NSPoint(x: 36, y: 24))
                anim.duration = 4.5
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                orb.add(anim, forKey: "drift")
            }

            let cardWidth: CGFloat = min(980, frameRect.width - 120)
            let cardHeight: CGFloat = 210
            card.frame = NSRect(
                x: (frameRect.width - cardWidth) / 2,
                y: frameRect.height - cardHeight - 48,
                width: cardWidth,
                height: cardHeight
            )
            card.material = .hudWindow
            card.blendingMode = .withinWindow
            card.state = .active
            card.wantsLayer = true
            card.layer?.cornerRadius = 22
            card.layer?.borderWidth = 1.2
            addSubview(card)

            headerPill.wantsLayer = true
            headerPill.frame = NSRect(x: 26, y: cardHeight - 52, width: cardWidth - 52, height: 32)
            headerPill.layer?.cornerRadius = 16
            card.addSubview(headerPill)

            headerLabel.font = .systemFont(ofSize: 15, weight: .semibold)
            headerLabel.frame = NSRect(x: 14, y: 6, width: cardWidth - 80, height: 20)
            headerPill.addSubview(headerLabel)

            textLabel.frame = NSRect(x: 28, y: 20, width: cardWidth - 56, height: cardHeight - 84)
            textLabel.maximumNumberOfLines = 3
            textLabel.lineBreakMode = .byWordWrapping
            textLabel.allowsEditingTextAttributes = true
            card.addSubview(textLabel)

            updateAppearance()
            updateText()
        }

        required init?(coder: NSCoder) { nil }

        func setSceneTitle(_ title: String) {
            headerLabel.stringValue = title
        }

        private func updateAppearance() {
            if darkMode {
                gradient.colors = [
                    NSColor(srgbRed: 0.03, green: 0.07, blue: 0.16, alpha: 1).cgColor,
                    NSColor(srgbRed: 0.06, green: 0.14, blue: 0.28, alpha: 1).cgColor
                ]
                orbA.colors = [
                    NSColor(srgbRed: 0.0, green: 0.55, blue: 1.0, alpha: 0.45).cgColor,
                    NSColor(srgbRed: 0.0, green: 0.55, blue: 1.0, alpha: 0.0).cgColor
                ]
                orbB.colors = [
                    NSColor(srgbRed: 0.48, green: 0.28, blue: 0.96, alpha: 0.40).cgColor,
                    NSColor(srgbRed: 0.48, green: 0.28, blue: 0.96, alpha: 0.0).cgColor
                ]
                card.appearance = NSAppearance(named: .darkAqua)
                card.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
                headerPill.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
                headerLabel.textColor = NSColor(srgbRed: 0.46, green: 0.85, blue: 1.0, alpha: 1)
            } else {
                gradient.colors = [
                    NSColor(srgbRed: 0.85, green: 0.94, blue: 1.0, alpha: 1).cgColor,
                    NSColor(srgbRed: 0.78, green: 0.89, blue: 0.99, alpha: 1).cgColor
                ]
                orbA.colors = [
                    NSColor(srgbRed: 0.25, green: 0.78, blue: 1.0, alpha: 0.55).cgColor,
                    NSColor(srgbRed: 0.25, green: 0.78, blue: 1.0, alpha: 0.0).cgColor
                ]
                orbB.colors = [
                    NSColor(srgbRed: 0.62, green: 0.50, blue: 1.0, alpha: 0.40).cgColor,
                    NSColor(srgbRed: 0.62, green: 0.50, blue: 1.0, alpha: 0.0).cgColor
                ]
                card.appearance = NSAppearance(named: .aqua)
                card.layer?.borderColor = NSColor.white.withAlphaComponent(0.85).cgColor
                headerPill.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.10).cgColor
                headerLabel.textColor = NSColor(srgbRed: 0.0, green: 0.42, blue: 0.88, alpha: 1)
            }
            updateText()
        }

        private func updateText() {
            let fg = darkMode ? NSColor.white : NSColor(srgbRed: 0.08, green: 0.11, blue: 0.18, alpha: 1)
            let font = NSFont.systemFont(ofSize: 28, weight: .regular)
            let para = NSMutableParagraphStyle()
            para.lineSpacing = 8
            let result = NSMutableAttributedString(
                string: committed,
                attributes: [.font: font, .foregroundColor: fg, .paragraphStyle: para]
            )
            if !marked.isEmpty {
                result.append(NSAttributedString(
                    string: marked,
                    attributes: [
                        .font: font,
                        .foregroundColor: darkMode ? NSColor(srgbRed: 0.52, green: 0.86, blue: 1.0, alpha: 1) : NSColor.systemBlue,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                        .paragraphStyle: para
                    ]
                ))
            }
            result.append(NSAttributedString(
                string: "▏",
                attributes: [.font: font, .foregroundColor: NSColor.systemBlue, .paragraphStyle: para]
            ))
            textLabel.attributedStringValue = result
        }

        func caretScreenRect(in window: NSWindow) -> NSRect {
            let lines = committed.split(separator: "\n", omittingEmptySubsequences: false)
            let lastLine = String(lines.last ?? "") + marked
            let font = NSFont.systemFont(ofSize: 28, weight: .regular)
            let width = (lastLine as NSString).size(withAttributes: [.font: font]).width
            let lineIndex = max(0, lines.count - 1)
            let localX = min(card.frame.maxX - 380, card.frame.minX + 28 + width)
            let localY = card.frame.maxY - 96 - CGFloat(lineIndex) * 42
            let winRect = convert(NSRect(x: localX, y: localY, width: 2, height: 32), to: nil)
            return window.convertToScreen(winRect)
        }
    }

    private final class DemoClient: NSObject, IMKTextInput {
        var bundleID = "com.apple.TextEdit"
        weak var stage: StageView?
        weak var window: NSWindow?

        private func text(_ value: Any?) -> String {
            (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        }

        func insertText(_ value: Any?, replacementRange: NSRange) {
            stage?.committed += text(value)
            stage?.marked = ""
        }

        func setMarkedText(_ value: Any?, selectionRange: NSRange, replacementRange: NSRange) {
            stage?.marked = text(value)
        }

        func attributes(forCharacterIndex index: Int, lineHeightRectangle: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
            if let stage, let window {
                lineHeightRectangle?.pointee = stage.caretScreenRect(in: window)
            }
            return [:]
        }

        func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
        func markedRange() -> NSRange {
            let count = stage?.marked.utf16.count ?? 0
            return NSRange(location: count == 0 ? NSNotFound : 0, length: count)
        }
        func attributedSubstring(from range: NSRange) -> NSAttributedString? { nil }
        func length() -> Int { (stage?.committed.utf16.count ?? 0) + (stage?.marked.utf16.count ?? 0) }
        func characterIndex(for point: NSPoint, tracking mode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { NSNotFound }
        func validAttributesForMarkedText() -> [Any]? { [] }
        func overrideKeyboard(withKeyboardNamed name: String?) {}
        func selectMode(_ mode: String?) {}
        func supportsUnicode() -> Bool { true }
        func bundleIdentifier() -> String? { bundleID }
        func windowLevel() -> CGWindowLevel { 0 }
        func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
        func uniqueClientIdentifierString() -> String? { bundleID }
        func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { .zero }
    }

    static func run() {
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let preferred = ProcessInfo.processInfo.environment["LIQUID_PREVIEW_SCREEN"] ?? "Agent Screen"
        guard let screen = NSScreen.screens.first(where: {
            $0.localizedName == preferred || $0.localizedName.hasPrefix(preferred)
        }) else {
            fputs("FAIL: screen '\(preferred)' not found\n", stderr)
            exit(1)
        }

        RimeEngine.shared.prepareAndWait()
        guard RimeEngine.shared.isReady else {
            fputs("FAIL: Rime not ready\n", stderr)
            exit(1)
        }
        NeuralRanker.shared.warmup()

        let stage = StageView(frame: NSRect(origin: .zero, size: screen.frame.size))
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .normal
        panel.hidesOnDeactivate = false
        panel.contentView = stage
        panel.setFrame(screen.frame, display: true)
        panel.orderFront(nil)

        let client = DemoClient()
        client.stage = stage
        client.window = panel
        let controller = InputController(server: nil, delegate: nil, client: nil)!
        controller.activateServer(client)

        var timeline: [(TimeInterval, () -> Void)] = []
        var cursor: TimeInterval = 0.6

        func after(_ dt: TimeInterval, _ block: @escaping () -> Void) {
            cursor += dt
            timeline.append((cursor, block))
        }

        func sendKey(_ chars: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: 0, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            )
            _ = controller.handle(event, client: client)
        }

        func typeString(_ s: String, interval: TimeInterval = 0.085) {
            for ch in s {
                let code = keyCodes[ch] ?? 0
                after(interval) {
                    if ch == "\n" {
                        stage.committed += "\n"
                    } else {
                        sendKey(String(ch), code)
                    }
                }
            }
        }

        func categoryControl() -> CategoryTrackingControl? {
            func find(in view: NSView?) -> CategoryTrackingControl? {
                guard let view else { return nil }
                if let c = view as? CategoryTrackingControl { return c }
                return view.subviews.lazy.compactMap { find(in: $0) }.first
            }
            guard let candWin = NSApp.windows.first(where: {
                $0.isVisible && $0.level == .popUpMenu && $0.screen == screen
            }) else { return nil }
            return find(in: candWin.contentView)
        }

        func dragFooter(from f0: CGFloat, to f1: CGFloat, steps: Int = 24, stepDelay: TimeInterval = 0.04) {
            after(0.1) {
                guard let ctrl = categoryControl(), let win = ctrl.window else { return }
                let pt = ctrl.convert(NSPoint(x: ctrl.bounds.minX + f0 * ctrl.bounds.width, y: ctrl.bounds.midY), to: nil)
                if let ev = NSEvent.mouseEvent(with: .leftMouseDown, location: pt, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1) {
                    NSApp.postEvent(ev, atStart: false)
                }
            }
            for i in 1...steps {
                let frac = f0 + (f1 - f0) * CGFloat(i) / CGFloat(steps)
                after(stepDelay) {
                    guard let ctrl = categoryControl(), let win = ctrl.window else { return }
                    let pt = ctrl.convert(NSPoint(x: ctrl.bounds.minX + frac * ctrl.bounds.width, y: ctrl.bounds.midY), to: nil)
                    if let ev = NSEvent.mouseEvent(with: .leftMouseDragged, location: pt, modifierFlags: [],
                                                   timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: win.windowNumber, context: nil, eventNumber: i + 1, clickCount: 1, pressure: 1) {
                        NSApp.postEvent(ev, atStart: false)
                    }
                }
            }
            after(0.12) {
                guard let ctrl = categoryControl(), let win = ctrl.window else { return }
                let pt = ctrl.convert(NSPoint(x: ctrl.bounds.minX + f1 * ctrl.bounds.width, y: ctrl.bounds.midY), to: nil)
                if let ev = NSEvent.mouseEvent(with: .leftMouseUp, location: pt, modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: win.windowNumber, context: nil, eventNumber: 99, clickCount: 1, pressure: 0) {
                    NSApp.postEvent(ev, atStart: false)
                }
            }
        }

        // Scene 1: Liquid Glass + Flow Expansion + Native .tabs Refraction Slider
        after(0.0) { stage.setSceneTitle("01 · 原生液态玻璃 · 单容器流式展开与折射滑块") }
        typeString("yetaiboli")
        after(0.85) { sendKey(" ", 49) }
        after(0.25) { stage.committed += "  " }
        typeString("nihao")
        after(0.45) { sendKey("", 125) } // Down -> expand flow grid
        after(0.55) { }
        dragFooter(from: 0.1, to: 0.7) // 词频 -> 表情
        after(0.55) { }
        dragFooter(from: 0.7, to: 0.3, steps: 16) // 表情 -> 部首
        after(0.55) { }
        dragFooter(from: 0.3, to: 0.1, steps: 12) // 部首 -> 词频
        after(0.35) { sendKey(" ", 49) }

        // Scene 2: Smart PinyinDecoder + Core ML NeuralRanker
        after(0.6) {
            stage.committed = ""
            stage.marked = ""
            stage.setSceneTitle("02 · 智能解码（模糊音 · 错键纠错 · 中英混输）· 本地 Core ML 重排")
        }
        typeString("surufa", interval: 0.08)
        after(0.75) { sendKey(" ", 49); stage.committed += "  " }
        typeString("woxiangqubeijin", interval: 0.075)
        after(0.75) { sendKey(" ", 49); stage.committed += "\n" }
        typeString("zhegeappzenmeyong", interval: 0.075)
        after(0.9) { sendKey(" ", 49) }

        // Scene 3: Dark Mode + Adaptive Host Accent + Math Symbols + Finale
        after(0.7) {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            stage.darkMode = true
            stage.committed = ""
            stage.marked = ""
            stage.setSceneTitle("03 · 暗色液态玻璃 · 宿主强调色 · 数学符号网格（⌥\\）")
        }
        typeString("liuguangyicai", interval: 0.08)
        for (bundle, delay) in [("com.apple.Notes", 0.85), ("com.apple.mail", 0.75), ("com.apple.freeform", 0.75), ("com.apple.TextEdit", 0.55)] {
            after(delay) {
                client.bundleID = bundle
                AccentStore.shared.update(bundleIdentifier: bundle)
            }
        }
        after(0.25) { sendKey(" ", 49); stage.committed += "  " }
        after(0.35) { sendKey("\\", 42, flags: .option) }
        after(0.55) { sendKey("", 125) } // Expand math symbol grid
        after(0.85) { sendKey(" ", 49); stage.committed += "\n" }
        typeString("rangmeiyiciqiaojidourushuibanziran", interval: 0.065)
        after(0.95) { sendKey(" ", 49) }
        after(1.5) { NSApp.terminate(nil) }

        for (ts, action) in timeline {
            let timer = Timer(timeInterval: ts, repeats: false) { _ in action() }
            RunLoop.main.add(timer, forMode: .default)
            RunLoop.main.add(timer, forMode: .eventTracking)
        }
        NSApp.run()
    }
}
