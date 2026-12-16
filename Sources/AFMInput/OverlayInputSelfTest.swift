import AppKit
import InputMethodKit
import RimeKit

enum OverlayInputSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class Client: NSObject, IMKTextInput {
        let identifier: String
        let caret: NSRect
        var alternateCaret: NSRect?
        var marked = ""
        var commits: [String] = []
        var caretReads = 0
        var setMarkedCount = 0

        init(identifier: String, caret: NSRect) {
            self.identifier = identifier
            self.caret = caret
        }

        private func text(_ value: Any?) -> String {
            (value as? NSAttributedString)?.string ?? (value as? String ?? "")
        }

        func insertText(_ value: Any?, replacementRange: NSRange) { commits.append(text(value)); marked = "" }
        func setMarkedText(_ value: Any?, selectionRange: NSRange, replacementRange: NSRange) {
            marked = text(value)
            setMarkedCount += 1
        }
        func attributes(forCharacterIndex index: Int, lineHeightRectangle: UnsafeMutablePointer<NSRect>?) -> [AnyHashable: Any]? {
            caretReads += 1
            lineHeightRectangle?.pointee = alternateCaret ?? caret
            return [:]
        }
        func selectedRange() -> NSRange { NSRange(location: 0, length: 0) }
        func markedRange() -> NSRange { NSRange(location: marked.isEmpty ? NSNotFound : 0, length: marked.utf16.count) }
        func attributedSubstring(from range: NSRange) -> NSAttributedString? { nil }
        func length() -> Int { marked.utf16.count }
        func characterIndex(for point: NSPoint, tracking mode: IMKLocationToOffsetMappingMode, inMarkedRange: UnsafeMutablePointer<ObjCBool>?) -> Int { NSNotFound }
        func validAttributesForMarkedText() -> [Any]? { [] }
        func overrideKeyboard(withKeyboardNamed name: String?) {}
        func selectMode(_ mode: String?) {}
        func supportsUnicode() -> Bool { true }
        func bundleIdentifier() -> String? { identifier }
        func windowLevel() -> CGWindowLevel { 0 }
        func supportsProperty(_ property: TSMDocumentPropertyTag) -> Bool { false }
        func uniqueClientIdentifierString() -> String? { identifier }
        func string(from range: NSRange, actualRange: NSRangePointer?) -> String? { nil }
        func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect { caret }
    }

    static func run() throws {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        guard let isolatedPath = environment["CFFIXED_USER_HOME"],
              home == URL(fileURLWithPath: isolatedPath, isDirectory: true).resolvingSymlinksInPath(),
              home.lastPathComponent.hasPrefix("liquid-overlay-"),
              environment["LIQUID_RIME_SHARED_DIR"] != nil else {
            throw Failure(message: "Use a fresh liquid-overlay-… test home and LIQUID_RIME_SHARED_DIR")
        }
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        guard let screenName = environment["LIQUID_PREVIEW_SCREEN"],
              let screen = NSScreen.screens.first(where: { $0.localizedName == screenName }) else {
            throw Failure(message: "Set LIQUID_PREVIEW_SCREEN to the target virtual display")
        }
        let caret = NSRect(x: screen.visibleFrame.minX + 80, y: screen.visibleFrame.midY, width: 1, height: 18)
        let overlay = Client(identifier: "com.apple.Spotlight", caret: caret)
        guard let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, front != overlay.identifier else {
            throw Failure(message: "The fixture requires a frontmost application other than Spotlight")
        }
        RimeEngine.shared.prepareAndWait()
        guard RimeEngine.shared.isReady else { throw Failure(message: "Rime not ready") }
        let hostCaret = screen.visibleFrame.width >= 1000
            ? caret.offsetBy(dx: 460, dy: 140)
            : caret.offsetBy(dx: 0, dy: 140)
        let host = Client(identifier: front, caret: hostCaret)
        let overlayController = InputController(server: nil, delegate: nil, client: nil)!
        let hostController = InputController(server: nil, delegate: nil, client: nil)!
        func key(_ controller: InputController, _ client: Client, _ text: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) -> Bool {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                        windowNumber: 0, context: nil, characters: text,
                                        charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            return controller.handle(event, client: client)
        }
        func typeNihao() throws {
            for (letter, code) in zip("nihao", [UInt16(45), 34, 4, 0, 31]) {
                guard key(overlayController, overlay, String(letter), code) else { throw Failure(message: "Unhandled \(letter)") }
            }
            guard overlay.marked.replacingOccurrences(of: " ", with: "") == "nihao", overlay.caretReads > 0 else {
                throw Failure(message: "Five keys consumed, marked='\(overlay.marked)', candidate caret reads=\(overlay.caretReads)")
            }
        }
        overlayController.activateServer(overlay)
        try typeNihao()
        guard let candidatePanel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible && $0.screen == screen }) else {
            throw Failure(message: "candidate panel missing before caret rejection")
        }
        let stableFrame = candidatePanel.frame
        func checkPosition(_ rect: NSRect, deleting: Bool, offset: CGFloat) throws {
            overlay.alternateCaret = rect
            let previousReads = overlay.caretReads
            let handled = key(overlayController, overlay, deleting ? "\u{7F}" : "o", deleting ? 51 : 31)
            let expected = stableFrame.offsetBy(dx: offset, dy: 0)
            guard handled, overlay.caretReads > previousReads,
                  overlay.marked.replacingOccurrences(of: " ", with: "") == (deleting ? "nihao" : "nihaoo"),
                  candidatePanel.isVisible, candidatePanel.frame == expected else {
                throw Failure(message: "caret \(rect), expected \(expected), got \(candidatePanel.frame), marked=\(overlay.marked)")
            }
        }
        try checkPosition(NSRect(x: 0, y: 0, width: 0, height: 18), deleting: false, offset: 0)
        try checkPosition(.null, deleting: true, offset: 0)
        try checkPosition(caret.offsetBy(dx: -100_000, dy: 0), deleting: false, offset: 0)
        var insertionPoint = caret.offsetBy(dx: 32, dy: 0)
        insertionPoint.size.width = 0
        try checkPosition(insertionPoint, deleting: true, offset: 32)
        if screen.visibleFrame.width >= 1000 {
            try checkPosition(caret.offsetBy(dx: 460, dy: 0), deleting: false, offset: 32)
            try checkPosition(caret, deleting: true, offset: 0)
            try checkPosition(caret.offsetBy(dx: 460, dy: 0), deleting: false, offset: 0)
            try checkPosition(caret.offsetBy(dx: 468, dy: 0), deleting: true, offset: 468)
        }
        overlay.alternateCaret = nil
        guard !key(overlayController, overlay, " ", 49, flags: .command),
              key(overlayController, overlay, " ", 49), overlay.commits == ["你好"], overlay.marked.isEmpty else {
            throw Failure(message: "Command-Space or Chinese commit failed: \(overlay.commits)")
        }
        try typeNihao()
        hostController.activateServer(host)
        guard key(hostController, host, "a", 0), host.marked == "a" else { throw Failure(message: "Host did not receive its own preedit") }
        if screen.visibleFrame.width >= 1000 {
            guard let hostPanel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible && $0.screen == screen }),
                  hostPanel.frame.minX > stableFrame.minX + 300 else {
                throw Failure(message: "Client switch did not reset caret anchor")
            }
        }
        let previousReads = overlay.caretReads
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 1))
        guard overlay.caretReads == previousReads, host.marked == "a" else { throw Failure(message: "Late overlay result repainted the host panel") }
        overlayController.deactivateServer(overlay)
        guard NSApp.windows.contains(where: { $0 is NSPanel && $0.isVisible && $0.screen == screen }),
              key(hostController, host, "\u{1B}", 53), host.marked.isEmpty, host.commits.isEmpty else {
            throw Failure(message: "Late overlay deactivation disturbed the host composition")
        }
        hostController.deactivateServer(host)

        let originalCapsSwitch = InputController.capsLockSwitchesInputSource
        defer { InputController.capsLockSwitchesInputSource = originalCapsSwitch }

        func flagsChanged(_ controller: InputController, _ client: Client, flags: NSEvent.ModifierFlags) {
            if let event = NSEvent.keyEvent(
                with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: 57
            ) {
                _ = controller.handle(event, client: client)
            }
        }
        func typeHello(_ controller: InputController, _ client: Client) throws {
            for (letter, code) in zip("hello", [UInt16(4), 14, 37, 37, 31]) {
                guard key(controller, client, String(letter), code) else { throw Failure(message: "Unhandled \(letter)") }
            }
            guard client.marked == "hello" else {
                throw Failure(message: "Expected marked 'hello', got '\(client.marked)'")
            }
        }

        // Case A: 系统开启 Caps Lock 切换输入源，切离前 Caps Lock 不清空预编辑
        InputController.capsLockSwitchesInputSource = { true }
        overlayController.activateServer(overlay)
        try typeHello(overlayController, overlay)
        flagsChanged(overlayController, overlay, flags: .capsLock)
        flagsChanged(overlayController, overlay, flags: [])
        guard overlay.marked == "hello" else {
            throw Failure(message: "Caps Lock wiped preedit before switch: '\(overlay.marked)'")
        }
        let markedBeforeCommit = overlay.setMarkedCount
        overlayController.commitComposition(overlay)
        overlayController.deactivateServer(overlay)
        guard overlay.commits.last == "hello", overlay.marked.isEmpty, overlay.setMarkedCount == markedBeforeCommit else {
            throw Failure(message: "Case A commit/marked failed: commits=\(overlay.commits) marked='\(overlay.marked)'")
        }

        // Case B: 系统未开启 Caps Lock 切换输入源，Rime Caps_Lock: clear 前先提交原文
        InputController.capsLockSwitchesInputSource = { false }
        overlayController.activateServer(overlay)
        try typeHello(overlayController, overlay)
        flagsChanged(overlayController, overlay, flags: .capsLock)
        guard overlay.commits.last == "hello", overlay.marked.isEmpty else {
            throw Failure(message: "Case B Caps Lock lost composition: commits=\(overlay.commits) marked='\(overlay.marked)'")
        }
        flagsChanged(overlayController, overlay, flags: [])
        overlayController.deactivateServer(overlay)

        // Case C: 第三方切换跳过 deactivateServer 时兜底提交
        overlayController.activateServer(overlay)
        try typeNihao()
        InputController.finalizeStrandedComposition()
        guard overlay.commits.last == "nihao", overlay.marked.isEmpty else {
            throw Failure(message: "Case C stranded composition not committed: commits=\(overlay.commits) marked='\(overlay.marked)'")
        }

        print("PASS: non-frontmost IMK client: nihao → 你好; Command-Space passed through; delayed suggestions and deactivation did not disturb the next client")
    }
}
