import AppKit
import ApplicationServices
import Foundation
import IMECore

enum ContextHotwordSource: String {
    case window
    case clipboard
}

struct ContextHotwordMatch: Equatable {
    let display: String
    let source: ContextHotwordSource
    let score: Int
}

/// 基于当前窗口标题/可见文本与剪贴板（严格受 `PrivacyGuard` 与敏感剪贴板类型保护）的纯内存热词索引。
/// 绝不落盘、绝不写入 `PersonalRanking`、绝不同步到云端或 gbrain。
final class ContextHotwordStore {
    static let shared = ContextHotwordStore()

    private struct Bucket {
        var entries: [GbrianName]
        var updatedAt: Date
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.gnawlrak.liquid.context-hotwords", qos: .utility)

    private let windowTTL: TimeInterval = 600
    private let clipboardTTL: TimeInterval = 180
    private let refreshCooldown: TimeInterval = 2.0
    private let maxHosts = 12
    private let maxTermsPerSource = 40

    private var windowBuckets: [String: Bucket] = [:]
    private var clipboardBucket: Bucket?
    private var lastRefreshAt: [String: Date] = [:]
    private var lastPasteboardChangeCount: Int = -1

    private init() {}

    var activeTermCount: Int {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        var unique = Set<String>()
        for (_, bucket) in windowBuckets where now.timeIntervalSince(bucket.updatedAt) <= windowTTL {
            for item in bucket.entries { unique.insert(item.display) }
        }
        if let clip = clipboardBucket, now.timeIntervalSince(clip.updatedAt) <= clipboardTTL {
            for item in clip.entries { unique.insert(item.display) }
        }
        return unique.count
    }

    func clear() {
        lock.lock()
        windowBuckets.removeAll()
        clipboardBucket = nil
        lastRefreshAt.removeAll()
        lock.unlock()
    }

    func allActiveTerms(for hostBundleID: String?, limit: Int = 20, now: Date = Date()) -> [String] {
        guard limit > 0, PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else { return [] }
        let host = Self.normalizeHost(hostBundleID)
        var terms: [String] = []
        var seen = Set<String>()
        lock.lock()
        if UserPrefs.windowHotwordsEnabled, !host.isEmpty,
           let bucket = windowBuckets[host], now.timeIntervalSince(bucket.updatedAt) <= windowTTL {
            for item in bucket.entries where seen.insert(item.display).inserted {
                terms.append(item.display)
            }
        }
        if UserPrefs.clipboardHotwordsEnabled,
           let clip = clipboardBucket, now.timeIntervalSince(clip.updatedAt) <= clipboardTTL {
            for item in clip.entries where seen.insert(item.display).inserted {
                terms.append(item.display)
            }
        }
        lock.unlock()
        return Array(terms.prefix(limit))
    }

    /// 在 `activateServer` / 切换宿主时异步刷新窗口与剪贴板热词；绝不阻塞主线程或弹窗索权。
    func refresh(hostBundleID: String?, pid: pid_t?) {
        guard PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else { return }
        let normalizedHost = Self.normalizeHost(hostBundleID)
        let now = Date()

        let shouldReadWindow: Bool = UserPrefs.windowHotwordsEnabled && AXIsProcessTrusted() && {
            guard !normalizedHost.isEmpty else { return false }
            lock.lock()
            let last = lastRefreshAt[normalizedHost] ?? .distantPast
            let allowed = now.timeIntervalSince(last) >= refreshCooldown
            if allowed { lastRefreshAt[normalizedHost] = now }
            lock.unlock()
            return allowed
        }()

        let clipboardCandidate = readClipboardIfChanged()
        if let clipboardCandidate {
            queue.async { [weak self] in
                self?.ingest(text: clipboardCandidate, source: .clipboard, hostBundleID: hostBundleID, now: now)
            }
        }

        guard shouldReadWindow else { return }
        queue.async { [weak self] in
            guard let self,
                  PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID),
                  let windowText = Self.readFocusedWindowText(pid: pid),
                  !windowText.isEmpty else {
                return
            }
            self.ingest(text: windowText, source: .window, hostBundleID: hostBundleID, now: Date())
        }
    }

    func ingest(text: String, source: ContextHotwordSource, hostBundleID: String?, now: Date = Date()) {
        guard PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else { return }
        switch source {
        case .window:
            guard UserPrefs.windowHotwordsEnabled else { return }
            let host = Self.normalizeHost(hostBundleID)
            guard !host.isEmpty else { return }
            let terms = Self.extractTerms(from: text).prefix(maxTermsPerSource)
            let entries = terms.compactMap { GbrianSync.buildNameEntry(display: $0) }
            guard !entries.isEmpty else { return }
            lock.lock()
            windowBuckets[host] = Bucket(entries: entries, updatedAt: now)
            if windowBuckets.count > maxHosts {
                let overflow = windowBuckets
                    .sorted { $0.value.updatedAt < $1.value.updatedAt }
                    .prefix(windowBuckets.count - maxHosts)
                for key in overflow.map(\.key) {
                    windowBuckets.removeValue(forKey: key)
                }
            }
            lock.unlock()
        case .clipboard:
            guard UserPrefs.clipboardHotwordsEnabled else { return }
            guard !Self.looksLikeSecretOrToken(text) else { return }
            let terms = Self.extractTerms(from: text).prefix(maxTermsPerSource)
            let entries = terms.compactMap { GbrianSync.buildNameEntry(display: $0) }
            guard !entries.isEmpty else { return }
            lock.lock()
            clipboardBucket = Bucket(entries: entries, updatedAt: now)
            lock.unlock()
        }
    }

    func matches(
        for preedit: String,
        hostBundleID: String?,
        limit: Int = 2,
        scene: InputScene? = nil,
        now: Date = Date()
    ) -> [ContextHotwordMatch] {
        guard limit > 0, PrivacyGuard.allowsContextAccess(hostBundleID: hostBundleID) else { return [] }
        let normalizedInput = preedit.lowercased().filter { $0.isLetter || $0.isNumber }
        guard normalizedInput.count >= 2 else { return [] }

        let activeScene = scene ?? SceneRouter.effectiveScene(for: hostBundleID)
        let host = Self.normalizeHost(hostBundleID)

        var windowEntries: [GbrianName] = []
        var clipboardEntries: [GbrianName] = []

        lock.lock()
        if UserPrefs.windowHotwordsEnabled,
           !host.isEmpty,
           let bucket = windowBuckets[host],
           now.timeIntervalSince(bucket.updatedAt) <= windowTTL {
            windowEntries = bucket.entries
        }
        if UserPrefs.clipboardHotwordsEnabled,
           let clip = clipboardBucket,
           now.timeIntervalSince(clip.updatedAt) <= clipboardTTL {
            clipboardEntries = clip.entries
        }
        lock.unlock()

        func filterMatch(_ match: GbrianNameMatch) -> Bool {
            if match.score >= 900 { return true }
            if activeScene == .code,
               normalizedInput.count >= 4,
               match.score >= 700,
               Self.isPureLatinIdentifier(match.display) {
                return true
            }
            return false
        }

        var combined: [ContextHotwordMatch] = []
        if !windowEntries.isEmpty {
            let hits = GbrianSync.matchNames(preedit: normalizedInput, people: windowEntries, limit: limit * 2)
                .filter(filterMatch)
                .map { ContextHotwordMatch(display: $0.display, source: .window, score: $0.score + 20) }
            combined.append(contentsOf: hits)
        }
        if !clipboardEntries.isEmpty {
            let hits = GbrianSync.matchNames(preedit: normalizedInput, people: clipboardEntries, limit: limit * 2)
                .filter(filterMatch)
                .map { ContextHotwordMatch(display: $0.display, source: .clipboard, score: $0.score) }
            combined.append(contentsOf: hits)
        }

        var bestByDisplay: [String: ContextHotwordMatch] = [:]
        for item in combined {
            if let existing = bestByDisplay[item.display], existing.score >= item.score {
                continue
            }
            bestByDisplay[item.display] = item
        }
        return bestByDisplay.values
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.display.count < rhs.display.count
            }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - 敏感剪贴板检测与防泄露过滤

    static func isSensitivePasteboardTypes(_ types: Set<String>) -> Bool {
        let exactSensitive: Set<String> = [
            "org.nspasteboard.concealedtype",
            "org.nspasteboard.transienttype",
            "org.nspasteboard.autogeneratedtype",
            "com.agilebits.onepassword",
            "de.petermaurer.transientpasteboardtype",
            "com.typeit4me.clipping",
        ]
        for raw in types {
            let lower = raw.lowercased()
            if exactSensitive.contains(lower)
                || lower.contains("concealed")
                || lower.contains("password") {
                return true
            }
        }
        return false
    }

    static func looksLikeSecretOrToken(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 2000 { return true }
        if trimmed.contains("-----BEGIN ") { return true }
        if trimmed.hasPrefix("sk-") || trimmed.hasPrefix("ghp_") || trimmed.hasPrefix("gho_")
            || trimmed.hasPrefix("glpat-") || trimmed.hasPrefix("xoxb-") || trimmed.hasPrefix("eyJ") {
            return true
        }
        // 连续 >=24 位的十六进制或疑似密钥串（无空格）
        if trimmed.count >= 24,
           !trimmed.contains(where: \.isWhitespace),
           trimmed.allSatisfy({ $0.isHexDigit || $0 == "-" || $0 == "_" }) {
            return true
        }
        return false
    }

    // MARK: - 词条抽取

    static func extractTerms(from text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var result: [String] = []
        var seen = Set<String>()

        func append(_ raw: String) {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard term.count >= 2, term.count <= 24 else { return }
            if seen.insert(term).inserted {
                result.append(term)
            }
        }

        // 1) 书名号、引号、方括号内的核心实体优先
        let bracketPattern = #"[《「【"']([^》」】"'\n]{2,16})[》」】"']"#
        if let regex = try? NSRegularExpression(pattern: bracketPattern) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches where match.numberOfRanges > 1 {
                let inner = ns.substring(with: match.range(at: 1))
                if containsCJK(inner) || isTechnicalIdentifier(inner) {
                    append(inner)
                }
            }
        }

        // 2) 连续 2~8 字 CJK 词段（按常见虚词/停用字切分）
        let cjkStopwords: Set<Character> = Set("的了在是我有和就不人都一个上也很到说要去你会着没有看好自己这那吗呢啊吧哦嗯与及或把被让给从对向把为着以")
        var cjkRun = ""
        func flushCJK() {
            guard cjkRun.count >= 2 else {
                cjkRun = ""
                return
            }
            if cjkRun.count <= 8 {
                append(cjkRun)
            } else {
                // 超长连续句截出前 6 字和后 6 字，避免整句充当热词
                append(String(cjkRun.prefix(6)))
                append(String(cjkRun.suffix(6)))
            }
            cjkRun = ""
        }
        for ch in text {
            if isCJKCharacter(ch), !cjkStopwords.contains(ch) {
                cjkRun.append(ch)
            } else {
                flushCJK()
            }
        }
        flushCJK()

        // 3) 技术标识符（CamelCase / PascalCase / snake_case / hyphen-case / 带数字）
        let idPattern = #"\b[A-Za-z][A-Za-z0-9_.\-]{2,23}\b"#
        if let regex = try? NSRegularExpression(pattern: idPattern) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let token = ns.substring(with: match.range)
                if isTechnicalIdentifier(token) {
                    append(token)
                }
            }
        }

        return result
    }

    // MARK: - 系统读取

    private func readClipboardIfChanged() -> String? {
        guard UserPrefs.clipboardHotwordsEnabled else { return nil }
        let pb = NSPasteboard.general
        let currentCount = pb.changeCount
        lock.lock()
        let unchanged = (currentCount == lastPasteboardChangeCount)
        if !unchanged { lastPasteboardChangeCount = currentCount }
        lock.unlock()
        guard !unchanged else { return nil }

        let typeSet = Set((pb.types ?? []).map(\.rawValue))
        guard !Self.isSensitivePasteboardTypes(typeSet) else { return nil }
        guard let text = pb.string(forType: .string), !Self.looksLikeSecretOrToken(text) else {
            return nil
        }
        return text
    }

    private static func readFocusedWindowText(pid: pid_t?) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let targetApp: AXUIElement? = pid.map { AXUIElementCreateApplication($0) }
        var parts: [String] = []

        if let app = targetApp {
            AXUIElementSetMessagingTimeout(app, 0.20)
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
               let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
                let win = unsafeBitCast(winRef, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(win, 0.20)
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let title = titleRef as? String, !title.isEmpty {
                    parts.append(title)
                }
            }
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.20)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
            AXUIElementSetMessagingTimeout(element, 0.20)
            var roleRef: CFTypeRef?
            let role = (AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success)
                ? (roleRef as? String) : nil
            var subroleRef: CFTypeRef?
            let subrole = (AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success)
                ? (subroleRef as? String) : nil

            let isSecureField = (role == "AXSecureTextField") || (subrole == kAXSecureTextFieldSubrole as String)
            if !isSecureField {
                var countRef: CFTypeRef?
                let charCount = (AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success)
                    ? (countRef as? Int ?? 0) : 0
                var grabbedPrefix: String?
                if charCount > 0, let rangeType = AXValueType(rawValue: kAXValueCFRangeType) {
                    var sliceRange = CFRange(location: 0, length: min(600, charCount))
                    if let paramRange = AXValueCreate(rangeType, &sliceRange) {
                        var sliceRef: CFTypeRef?
                        if AXUIElementCopyParameterizedAttributeValue(
                            element,
                            kAXStringForRangeParameterizedAttribute as CFString,
                            paramRange,
                            &sliceRef
                        ) == .success, let slice = sliceRef as? String, !slice.isEmpty {
                            grabbedPrefix = slice
                        }
                    }
                }
                if let grabbedPrefix {
                    parts.append(grabbedPrefix)
                } else if charCount <= 20_000 {
                    var valueRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
                       let whole = valueRef as? String, !whole.isEmpty {
                        parts.append(String(whole.prefix(600)))
                    }
                }
            }
        }

        let joined = parts.joined(separator: "\n")
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Helpers

    private static func normalizeHost(_ bundleID: String?) -> String {
        (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isCJKCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3400...0x4DBF).contains($0.value) || (0x4E00...0x9FFF).contains($0.value) }
    }

    private static func isPureLatinIdentifier(_ s: String) -> Bool {
        !containsCJK(s) && s.unicodeScalars.contains { $0.isASCII && CharacterSet.letters.contains($0) }
    }

    private static let englishStopwords: Set<String> = [
        "the", "and", "for", "with", "that", "this", "from", "have", "are", "was", "were",
        "not", "but", "you", "all", "can", "her", "his", "one", "our", "out", "use",
        "http", "https", "www", "com", "org", "net", "true", "false", "null", "none",
    ]

    private static func isTechnicalIdentifier(_ token: String) -> Bool {
        guard token.count >= 3, token.count <= 24 else { return false }
        let lower = token.lowercased()
        if englishStopwords.contains(lower) { return false }
        let hasUpperAfterFirst = token.dropFirst().contains { $0.isUppercase }
        let hasSeparatorOrDigit = token.contains("_") || token.contains("-") || token.contains(".")
            || token.contains(where: \.isNumber)
        return hasUpperAfterFirst || hasSeparatorOrDigit
    }
}
