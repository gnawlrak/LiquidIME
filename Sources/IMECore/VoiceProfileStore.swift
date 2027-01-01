import Foundation

/// 不可变快照，供 `VoicePostProcessor` 推理安全读取。
public struct VoiceProfileSnapshot: Equatable, Sendable {
    public let glossary: [String]
    public let corrections: [String: String]
    public let styleRules: VoiceStyleRules
    public let styleSummary: [String]
    public let examples: [VoiceEditExample]

    public init(
        glossary: [String] = [],
        corrections: [String: String] = [:],
        styleRules: VoiceStyleRules = VoiceStyleRules(),
        styleSummary: [String] = [],
        examples: [VoiceEditExample] = []
    ) {
        self.glossary = glossary
        self.corrections = corrections
        self.styleRules = styleRules
        self.styleSummary = styleSummary
        self.examples = examples
    }
}

/// 三层可观测本地语音自适应学习引擎：
/// - Layer 1: 特殊词汇表 (`glossary`) 与确定性误听纠错映射 (`corrections`)
/// - Layer 2: 改写对比学习样本 (`editExamples`, 最多 50 条) + 重复纠错自动晋升
/// - Layer 3: 分场景语气规则 (`styleRulesByScene`) 与周期提炼的风格摘要 (`learnedStyleSummary`)
public final class VoiceProfileStore {
    public static let shared = VoiceProfileStore()

    public struct PromotionCandidate: Equatable, Sendable, Identifiable {
        public let wrong: String
        public let right: String
        public let count: Int
        public var id: String { "\(wrong)\u{1F}\(right)" }

        public init(wrong: String, right: String, count: Int) {
            self.wrong = wrong
            self.right = right
            self.count = count
        }
    }

    public struct PersistedData: Codable, Equatable {
        public var version: Int = 2
        public var glossary: [String] = []
        public var corrections: [String: String] = [:]
        public var editExamples: [VoiceEditExample] = []
        public var candidatePromotions: [String: Int] = [:]
        public var styleRulesByScene: [String: VoiceStyleRules] = [:]
        public var appStyleOverrides: [String: VoiceStyleRules] = [:]
        public var learnedStyleSummary: [String] = []
        public var editsSinceLastSummary: Int = 0

        public init() {}

        private enum CodingKeys: String, CodingKey {
            case version, glossary, corrections, editExamples, candidatePromotions, styleRulesByScene, appStyleOverrides, learnedStyleSummary, editsSinceLastSummary
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 2
            glossary = try c.decodeIfPresent([String].self, forKey: .glossary) ?? []
            corrections = try c.decodeIfPresent([String: String].self, forKey: .corrections) ?? [:]
            editExamples = try c.decodeIfPresent([VoiceEditExample].self, forKey: .editExamples) ?? []
            candidatePromotions = try c.decodeIfPresent([String: Int].self, forKey: .candidatePromotions) ?? [:]
            styleRulesByScene = try c.decodeIfPresent([String: VoiceStyleRules].self, forKey: .styleRulesByScene) ?? [:]
            appStyleOverrides = try c.decodeIfPresent([String: VoiceStyleRules].self, forKey: .appStyleOverrides) ?? [:]
            learnedStyleSummary = try c.decodeIfPresent([String].self, forKey: .learnedStyleSummary) ?? []
            editsSinceLastSummary = try c.decodeIfPresent(Int.self, forKey: .editsSinceLastSummary) ?? 0
        }
    }

    private let lock = NSLock()
    private let fileURL: URL
    private let maxExamples = 50
    private var data: PersistedData

    private static var defaultFileURL: URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_VOICE_PROFILE_PATH"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let folder = Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime"
            ? "LiquidIME" : "Liquid"
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(folder)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voice-profile.json")
    }

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL
        self.fileURL = resolvedURL
        if let raw = try? Data(contentsOf: resolvedURL),
           let decoded = try? JSONDecoder().decode(PersistedData.self, from: raw) {
            self.data = decoded
        } else {
            self.data = PersistedData()
        }
        ensureDefaultSceneRulesLocked()
    }

    // MARK: - Layer 1: 特殊词汇与纠错映射

    public var glossary: [String] {
        lock.lock()
        defer { lock.unlock() }
        return data.glossary
    }

    public var corrections: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return data.corrections
    }

    public var editExamplesCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return data.editExamples.count
    }

    public var learnedStyleSummary: [String] {
        lock.lock()
        defer { lock.unlock() }
        return data.learnedStyleSummary
    }

    public var shouldRefreshSummary: Bool {
        lock.lock()
        defer { lock.unlock() }
        return data.editsSinceLastSummary >= 8 && data.editExamples.count >= 4
    }

    public var pendingPromotions: [PromotionCandidate] {
        lock.lock()
        let pending = data.candidatePromotions
        let existing = data.corrections
        lock.unlock()
        return pending.compactMap { key, count in
            guard count < 2 else { return nil }
            let parts = key.split(separator: "\u{1F}", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let (wrong, right) = (parts[0], parts[1])
            guard existing[wrong] == nil else { return nil }
            return PromotionCandidate(wrong: wrong, right: right, count: count)
        }
        .sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.wrong < $1.wrong
        }
    }

    public func promoteCandidate(wrong: String, right: String) {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !r.isEmpty, w != r else { return }
        lock.lock()
        data.corrections[w] = r
        if !data.glossary.contains(r) {
            data.glossary.append(r)
        }
        data.candidatePromotions.removeValue(forKey: "\(w)\u{1F}\(r)")
        saveLocked()
        lock.unlock()
    }

    public func addGlossaryTerm(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.lock()
        if !data.glossary.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            data.glossary.append(trimmed)
            saveLocked()
        }
        lock.unlock()
    }

    public func removeGlossaryTerm(_ term: String) {
        lock.lock()
        data.glossary.removeAll { $0 == term }
        saveLocked()
        lock.unlock()
    }

    public func setCorrection(wrong: String, right: String) {
        let w = wrong.trimmingCharacters(in: .whitespacesAndNewlines)
        let r = right.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty, !r.isEmpty, w != r else { return }
        lock.lock()
        data.corrections[w] = r
        if !data.glossary.contains(r) {
            data.glossary.append(r)
        }
        saveLocked()
        lock.unlock()
    }

    public func removeCorrection(wrong: String) {
        lock.lock()
        data.corrections.removeValue(forKey: wrong)
        saveLocked()
        lock.unlock()
    }

    public func applyDeterministicCorrections(to text: String) -> String {
        guard !text.isEmpty else { return text }
        lock.lock()
        let map = data.corrections
        lock.unlock()
        guard !map.isEmpty else { return text }
        var out = text
        for (wrong, right) in map.sorted(by: { $0.key.count > $1.key.count }) {
            out = out.replacingOccurrences(of: wrong, with: right)
        }
        return out
    }

    public func contextualTerms(merging external: [String], limit: Int = 60) -> [String] {
        lock.lock()
        let localGlossary = data.glossary
        let correctionTargets = Array(data.corrections.values)
        lock.unlock()
        var seen = Set<String>()
        var result: [String] = []
        for term in (localGlossary + correctionTargets + external) {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= limit { break }
            }
        }
        return result
    }

    // MARK: - Layer 2: 改写对比学习与自动词条晋升

    @discardableResult
    public func recordEdit(
        raw: String,
        modelOutput: String,
        userFinal: String,
        scene: InputScene,
        hostBundleID: String? = nil
    ) -> (wrong: String, right: String)? {
        guard PrivacyGuard.allowsPersonalLearning(hostBundleID: hostBundleID) else { return nil }
        let r = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = modelOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        let u = userFinal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, u.count <= 300 else { return nil }

        lock.lock()
        defer { lock.unlock() }

        let example = VoiceEditExample(
            rawText: r,
            modelOutput: m,
            userFinal: u,
            sceneRaw: scene.rawValue,
            timestamp: Date()
        )
        data.editExamples.append(example)
        if data.editExamples.count > maxExamples {
            data.editExamples.removeFirst(data.editExamples.count - maxExamples)
        }
        data.editsSinceLastSummary += 1

        var promoted: (wrong: String, right: String)?
        // 若用户在模型输出后做了局部词替换，累计 >=2 次则自动晋升进 corrections
        if let pair = Self.extractSingleSpanSubstitution(from: m, to: u),
           pair.wrong.count >= 2, pair.wrong.count <= 16,
           pair.right.count >= 1, pair.right.count <= 24 {
            let tokenKey = "\(pair.wrong)\u{1F}\(pair.right)"
            let count = (data.candidatePromotions[tokenKey] ?? 0) + 1
            data.candidatePromotions[tokenKey] = count
            if count >= 2 {
                data.corrections[pair.wrong] = pair.right
                data.candidatePromotions.removeValue(forKey: tokenKey)
                if !data.glossary.contains(pair.right) {
                    data.glossary.append(pair.right)
                }
                promoted = pair
            }
        }

        saveLocked()
        return promoted
    }

    public func removeEditExample(_ example: VoiceEditExample) {
        lock.lock()
        data.editExamples.removeAll { $0.timestamp == example.timestamp && $0.userFinal == example.userFinal }
        saveLocked()
        lock.unlock()
    }

    public func recentExamples(limit: Int = 20) -> [VoiceEditExample] {
        lock.lock()
        defer { lock.unlock() }
        return Array(data.editExamples.suffix(limit))
    }

    public func relevantExamples(for text: String, scene: InputScene, limit: Int = 3) -> [VoiceEditExample] {
        lock.lock()
        let snapshot = data.editExamples
        lock.unlock()
        guard !snapshot.isEmpty, limit > 0 else { return [] }
        let inputChars = Set(text)
        let scored = snapshot.map { item -> (VoiceEditExample, Int) in
            let sceneBonus = item.sceneRaw == scene.rawValue ? 10 : 0
            let overlap = inputChars.intersection(Set(item.rawText)).count
            return (item, sceneBonus + overlap)
        }
        return scored
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.timestamp > rhs.0.timestamp
            }
            .prefix(limit)
            .map(\.0)
    }

    // MARK: - Layer 3: 分场景语气规则与摘要

    public func styleRules(for scene: InputScene) -> VoiceStyleRules {
        lock.lock()
        defer { lock.unlock() }
        return data.styleRulesByScene[scene.rawValue] ?? Self.defaultRules(for: scene)
    }

    public func setStyleRules(_ rules: VoiceStyleRules, for scene: InputScene) {
        lock.lock()
        data.styleRulesByScene[scene.rawValue] = rules
        saveLocked()
        lock.unlock()
    }

    public var appStyleOverrides: [String: VoiceStyleRules] {
        lock.lock()
        defer { lock.unlock() }
        return data.appStyleOverrides
    }

    public func setAppStyleRules(_ rules: VoiceStyleRules, for bundleID: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        lock.lock()
        data.appStyleOverrides[key] = rules
        saveLocked()
        lock.unlock()
    }

    public func removeAppStyleRules(for bundleID: String) {
        let key = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        data.appStyleOverrides.removeValue(forKey: key)
        saveLocked()
        lock.unlock()
    }

    public func effectiveStyleRules(for scene: InputScene, hostBundleID: String?) -> VoiceStyleRules {
        if let id = hostBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !id.isEmpty {
            lock.lock()
            let override = data.appStyleOverrides[id]
            lock.unlock()
            if let override { return override }
        }
        return styleRules(for: scene)
    }

    public func updateStyleSummary(_ lines: [String]) {
        let cleaned = lines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        lock.lock()
        data.learnedStyleSummary = Array(cleaned.prefix(5))
        data.editsSinceLastSummary = 0
        saveLocked()
        lock.unlock()
    }

    public func snapshot(for scene: InputScene, hostBundleID: String? = nil, matching text: String = "") -> VoiceProfileSnapshot {
        let rules = effectiveStyleRules(for: scene, hostBundleID: hostBundleID)
        let examples = relevantExamples(for: text, scene: scene, limit: 3)
        lock.lock()
        let gloss = data.glossary
        let corr = data.corrections
        let summary = data.learnedStyleSummary
        lock.unlock()
        return VoiceProfileSnapshot(
            glossary: gloss,
            corrections: corr,
            styleRules: rules,
            styleSummary: summary,
            examples: examples
        )
    }

    // MARK: - 导入导出与清理

    public func exportJSONData() throws -> Data {
        lock.lock()
        let copy = data
        lock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(copy)
    }

    @discardableResult
    public func importJSONData(_ raw: Data, merge: Bool = true) throws -> Int {
        let incoming = try JSONDecoder().decode(PersistedData.self, from: raw)
        lock.lock()
        defer { lock.unlock() }
        if !merge {
            data = incoming
            ensureDefaultSceneRulesLocked()
            saveLocked()
            return data.glossary.count + data.corrections.count + data.editExamples.count
        }
        for term in incoming.glossary where !data.glossary.contains(term) {
            data.glossary.append(term)
        }
        for (k, v) in incoming.corrections {
            data.corrections[k] = v
        }
        for ex in incoming.editExamples where !data.editExamples.contains(ex) {
            data.editExamples.append(ex)
        }
        if data.editExamples.count > maxExamples {
            data.editExamples.removeFirst(data.editExamples.count - maxExamples)
        }
        for (k, v) in incoming.styleRulesByScene {
            data.styleRulesByScene[k] = v
        }
        for (k, v) in incoming.appStyleOverrides {
            data.appStyleOverrides[k.lowercased()] = v
        }
        if !incoming.learnedStyleSummary.isEmpty {
            data.learnedStyleSummary = incoming.learnedStyleSummary
        }
        saveLocked()
        return data.glossary.count + data.corrections.count + data.editExamples.count
    }

    public func resetAll() {
        lock.lock()
        data = PersistedData()
        ensureDefaultSceneRulesLocked()
        saveLocked()
        lock.unlock()
    }

    // MARK: - Helpers

    private static func defaultRules(for scene: InputScene) -> VoiceStyleRules {
        switch scene {
        case .chat:
            return VoiceStyleRules(tone: .casual, stripTrailingPeriod: true, cjkLatinSpacing: true, autoListFormatting: false)
        case .document:
            return VoiceStyleRules(tone: .balanced, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: true)
        case .code:
            return VoiceStyleRules(tone: .balanced, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: false)
        case .browser, .general:
            return VoiceStyleRules(tone: .balanced, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: true)
        }
    }

    private func ensureDefaultSceneRulesLocked() {
        for scene in InputScene.allCases where data.styleRulesByScene[scene.rawValue] == nil {
            data.styleRulesByScene[scene.rawValue] = Self.defaultRules(for: scene)
        }
    }

    private func saveLocked() {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let encoded = try? JSONEncoder().encode(data) {
            try? encoded.write(to: fileURL, options: .atomic)
        }
    }

    /// 提取两段字符串之间的单处公共前后缀差（用于捕获局部词改写，如“明天去瑞姆开会”→“明天去Rime开会”）。
    static func extractSingleSpanSubstitution(from source: String, to target: String) -> (wrong: String, right: String)? {
        guard source != target else { return nil }
        let s = Array(source)
        let t = Array(target)
        var prefix = 0
        while prefix < s.count && prefix < t.count && s[prefix] == t[prefix] {
            prefix += 1
        }
        var sSuffix = s.count
        var tSuffix = t.count
        while sSuffix > prefix && tSuffix > prefix && s[sSuffix - 1] == t[tSuffix - 1] {
            sSuffix -= 1
            tSuffix -= 1
        }
        let wrong = String(s[prefix..<sSuffix]).trimmingCharacters(in: .whitespacesAndNewlines)
        let right = String(t[prefix..<tSuffix]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wrong.isEmpty, !right.isEmpty, wrong != right else { return nil }
        return (wrong, right)
    }
}
