import Foundation

final class PersonalRanking {
    static let shared = PersonalRanking(fileURL: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LiquidIME/personal-ranking.json"))

    private struct History: Codable {
        var counts: [String: Int] = [:]
        var lastChoices: [String: String] = [:]
        var phrases: [String: String] = [:]
        /// 个人搭配记忆:prev 词 → (拼音键\u{1F}词 → 次数)。本地隐私数据,不走 gbrain 同步
        var collocations: [String: [String: Int]]?

        private enum CodingKeys: String, CodingKey { case counts, lastChoices, phrases, collocations }

        /// phrases/collocations 是后加字段:旧 JSON 缺键时用 decodeIfPresent,避免解码失败丢掉 counts
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            counts = try c.decodeIfPresent([String: Int].self, forKey: .counts) ?? [:]
            lastChoices = try c.decodeIfPresent([String: String].self, forKey: .lastChoices) ?? [:]
            phrases = try c.decodeIfPresent([String: String].self, forKey: .phrases) ?? [:]
            collocations = try c.decodeIfPresent([String: [String: Int]].self, forKey: .collocations)
        }

        init() {}
    }

    private var history = History()
    private let fileURL: URL
    private let writer = DispatchQueue(label: "com.gnawlrak.liquid.personal-ranking", qos: .utility)

    init(fileURL: URL) {
        self.fileURL = fileURL
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([String: Int].self, from: data) {
            history.counts = legacy
        } else if let saved = try? decoder.decode(History.self, from: data) {
            history = saved
        }
    }

    var entryCount: Int { history.counts.count }
    var snapshot: [String: Int] { history.counts }

    static func inputKey(_ preedit: String) -> String {
        preedit.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func pendingPinyin(_ preedit: String) -> String {
        let suffix = preedit.reversed().prefix {
            $0.isASCII && ($0.isLetter || $0 == " " || $0 == "'")
        }
        return inputKey(String(suffix.reversed()))
    }

    static func consumedInput(before: String, remaining: String) -> String {
        let input = pendingPinyin(before)
        let tail = pendingPinyin(remaining)
        guard input.hasSuffix(tail) else { return "" }
        return String(input.dropLast(tail.count))
    }

    func lastChoice(for input: String) -> String? { history.lastChoices[input] }

    func prefixChoices(for syllables: [String]) -> [Int: String] {
        var choices: [Int: String] = [:]
        var prefix = ""
        for (index, syllable) in syllables.dropLast().enumerated() {
            prefix += Self.inputKey(syllable)
            choices[index + 1] = lastChoice(for: prefix)
        }
        return choices
    }

    func score(input: String, candidate: String, prev: String? = nil) -> Int {
        guard !input.isEmpty else { return 0 }
        let count = history.counts[key(input, candidate)] ?? 0
        var s = (lastChoice(for: input) == candidate ? 100 : 0) + min(99, max(0, count))
        // 个人搭配:上屏词 prev 之后同键选 candidate 的历史加权(封顶 80,压不过显式 lastChoice)
        if let prev, !prev.isEmpty {
            let c = history.collocations?[prev]?[key(input, candidate)] ?? 0
            if c > 0 {
                s += min(80, Int(15 * log2(Double(c + 1))))
            }
        }
        return s
    }

    func ordered<Item>(_ items: [Item], for input: String, text: (Item) -> String?, prev: String? = nil) -> [Item] {
        let scored = items.map { item in
            (item: item, score: text(item).map { score(input: input, candidate: $0, prev: prev) } ?? 0)
        }
        guard scored.contains(where: { $0.score > 0 }) else { return items }
        return scored.sorted { $0.score > $1.score }.map(\.item)
    }

    func record(input: String, candidate: String, explicit: Bool) {
        guard !input.isEmpty, !candidate.isEmpty else { return }
        let key = key(input, candidate)
        history.counts[key] = min(99, (history.counts[key] ?? 0) + 1)
        if explicit { history.lastChoices[input] = candidate }
        save()
    }

    /// 词组学习:分段选拼成的短语(键=各段拼音连写),同键打全拼时经 arrange 置顶直出
    func learnPhrase(key: String, phrase: String) {
        guard !key.isEmpty, !phrase.isEmpty else { return }
        if history.phrases.count >= 5000, history.phrases[key] == nil {
            history.phrases.removeValue(forKey: history.phrases.keys.first!)
        }
        history.phrases[key] = phrase
        // record 置 lastChoice + 计数:score=100 让 arrange 把词组排到首位并默认选中
        record(input: key, candidate: phrase, explicit: true)
    }

    func phrase(for key: String) -> String? {
        guard !key.isEmpty else { return nil }
        return history.phrases[key]
    }

    /// 个人搭配记忆:上屏词 prev 之后,同键选择 word 的共选次数 +1。
    /// 只记录 CJK 词;本地存储不进 gbrain 同步(隐私+体量)。
    func recordCollocation(prev: String, key: String, word: String) {
        guard !prev.isEmpty, !key.isEmpty, !word.isEmpty else { return }
        var dict = history.collocations ?? [:]
        var inner = dict[prev] ?? [:]
        let innerKey = key + "\u{1F}" + word
        inner[innerKey] = min(99, (inner[innerKey] ?? 0) + 1)
        if inner.count > 500 {   // 单个 prev 的搭配词条上限
            inner.removeValue(forKey: inner.keys.first!)
        }
        dict[prev] = inner
        if dict.count > 5000 {   // prev 词条上限
            dict.removeValue(forKey: dict.keys.first!)
        }
        history.collocations = dict
        save()
    }

    /// gbrain 页面可能被其他设备/agent 更新；只单调合并，不让远端把本地次数改小。
    @discardableResult
    func merge(_ remote: [String: Int]) -> Bool {
        var changed = false
        for (key, value) in remote {
            let capped = min(99, max(0, value))
            if capped > (history.counts[key] ?? 0) {
                history.counts[key] = capped
                changed = true
            }
        }
        if changed { save() }
        return changed
    }

    private func key(_ input: String, _ candidate: String) -> String {
        "\(input)\u{1F}\(candidate)"
    }

    private func save() {
        writer.async { [history, fileURL] in
            do {
                try JSONEncoder().encode(history).write(to: fileURL, options: .atomic)
            } catch {
                NSLog("Liquid: saving personal ranking failed (%ld)", (error as NSError).code)
            }
        }
    }

    func flush() { writer.sync {} }
}
