import Foundation

final class PersonalRanking {
    struct SyncState: Equatable {
        var counts: [String: Int] = [:]
        var lastChoices: [String: String] = [:]
        var phrases: [String: String] = [:]

        var isEmpty: Bool { counts.isEmpty && lastChoices.isEmpty && phrases.isEmpty }
        var entryCount: Int { counts.count + lastChoices.count + phrases.count }
    }

    private static var appFolderName: String {
        Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime" ? "LiquidIME" : "Liquid"
    }

    static let shared = PersonalRanking(fileURL: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/\(appFolderName)/personal-ranking.json"))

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

    private typealias Row = PersonalStore.Row
    private var history = History()
    private var host: String?
    private var hostChoices: [String: String] = [:]
    private var timestamps: [String: Double] = [:]
    private var rejected: [String: Double] = [:]
    private var aliases: [String: Set<String>] = [:]
    private(set) var englishTerms: [String: String] = [:]
    private let store: PersonalStore?
    private let now: () -> TimeInterval
    private let fileURL: URL
    private let writer = DispatchQueue(label: "com.gnawlrak.liquid.personal-ranking", qos: .utility)

    init(fileURL: URL, now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.fileURL = fileURL
        self.now = now
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let database = try? PersonalStore(url: fileURL.deletingPathExtension().appendingPathExtension("sqlite3"))
        let rows = try? database?.load()
        self.store = rows == nil ? nil : database
        if let rows, !rows.isEmpty {
            for row in rows {
                guard let value = row.value else { continue }
                switch row.kind {
                case "count": history.counts[row.key] = Int(value)
                case "last": history.lastChoices[row.key] = value
                case "phrase": history.phrases[row.key] = value
                case "host": hostChoices[row.key] = value
                case "english": englishTerms[row.key] = value
                case "seen": timestamps[row.key] = Double(value)
                case "reject": rejected[row.key] = Double(value)
                case "pair":
                    let keys = row.key.split(separator: "\u{1F}", maxSplits: 1)
                    if keys.count == 2 {
                        if history.collocations == nil { history.collocations = [:] }
                        history.collocations?[String(keys[0]), default: [:]][String(keys[1])] = Int(value)
                    }
                case "alias": aliases[String(row.key.prefix { $0 != "\u{1F}" }), default: []].insert(value)
                default: break
                }
            }
            return
        }
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode([String: Int].self, from: data) {
            history.counts = legacy
        } else if let saved = try? decoder.decode(History.self, from: data) {
            history = saved
        }
        var imported = history.counts.map { Row("count", $0.key, String($0.value)) }
        imported += history.lastChoices.map { Row("last", $0.key, $0.value) }
        imported += history.phrases.map { Row("phrase", $0.key, $0.value) }
        for (previous, counts) in history.collocations ?? [:] {
            imported += counts.map { Row("pair", key(previous, $0.key), String($0.value)) }
        }
        for (input, text) in history.lastChoices { imported += aliasRows(input: input, candidate: text) }
        store?.persist(imported)
    }

    func setHost(_ bundleID: String?) {
        host = bundleID?.isEmpty == false ? bundleID : nil
    }

    private func freshness(_ date: Double?, days: Double = 30) -> Double {
        guard let date else { return 1 }
        return exp2(-max(0, now() - date) / (86400 * days))
    }

    private func aliasRows(input: String, candidate: String) -> [Row] {
        if (2...24).contains(input.count), candidate.lowercased() == input,
           candidate.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) {
            englishTerms[input] = candidate
            // 英文词条同时进别名表:hermes 这类词库没有的专有名词,回车上屏两次后
            // 直打能经 personalCandidates 置顶,而不是只在解码器补位
            aliases[input, default: []].insert(candidate)
            return [Row("english", input, candidate), Row("alias", key(input, candidate), candidate)]
        }
        guard (2...12).contains(candidate.count), candidate.unicodeScalars.allSatisfy(\.properties.isIdeographic),
              let latin = candidate.applyingTransform(.mandarinToLatin, reverse: false)?
                .applyingTransform(.stripDiacritics, reverse: false) else { return [] }
        let parts = latin.lowercased().split(separator: " ")
        let initials = String(parts.compactMap(\.first))
        let full = parts.joined()
        guard parts.count == candidate.count, full == input || initials == input else { return [] }
        return [initials, full].map { spelling in
            aliases[spelling, default: []].insert(candidate)
            return Row("alias", key(spelling, candidate), candidate)
        }
    }

    func suggestions(for input: String, limit: Int) -> [String] {
        guard input.count >= 2, limit > 0 else { return [] }
        let words = aliases[input] ?? []
        return words.filter { score(input: input, candidate: $0) > 0 }.sorted { left, right in
            let lhs = score(input: input, candidate: left)
            let rhs = score(input: input, candidate: right)
            return lhs == rhs ? left < right : lhs > rhs
        }.prefix(limit).map { $0 }
    }

    var entryCount: Int { history.counts.count }
    var snapshot: [String: Int] { history.counts }
    var syncState: SyncState {
        SyncState(counts: history.counts, lastChoices: history.lastChoices, phrases: history.phrases)
    }

    var personalTermCount: Int {
        topPersonalTerms(limit: 120).count
    }

    /// 导出给语音热词与同音纠偏的高频个人词/自定义短语/英文术语。
    func topPersonalTerms(limit: Int = 25) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        func appendUnique(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 16 else { return }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        // 1. 英文术语 & 自定义短语优先
        for term in englishTerms.values {
            appendUnique(term)
            if result.count >= limit { return result }
        }
        for phrase in history.phrases.values {
            appendUnique(phrase)
            if result.count >= limit { return result }
        }
        // 2. 高频选词（count >= 2）
        let frequent = history.counts
            .compactMap { entry, count -> (String, Int)? in
                guard count >= 2 else { return nil }
                let parts = entry.split(separator: "\u{1F}", maxSplits: 1)
                let candidate = parts.count == 2 ? String(parts[1]) : entry
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.count >= 2, trimmed.count <= 12 else { return nil }
                return (trimmed, count)
            }
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0 < rhs.0
            }
        for (term, _) in frequent {
            appendUnique(term)
            if result.count >= limit { break }
        }
        return result
    }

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

    func lastChoice(for input: String) -> String? {
        if let host, let choice = hostChoices[key(host, input)] { return choice }
        return history.lastChoices[input]
    }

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
        let entry = key(input, candidate)
        let count = history.counts[entry] ?? 0
        let frequency = min(99, max(0, count))
        let bonus = lastChoice(for: input) == candidate ? 120 : 0
        var s = Int(Double(bonus + frequency) * freshness(timestamps[entry]))
        if aliases[input]?.contains(candidate) == true { s += 3 }
        if let date = rejected[entry] { s -= Int(250 * freshness(date, days: 2)) }
        // 个人搭配:上屏词 prev 之后同键选 candidate 的历史加权(封顶 80,压不过显式 lastChoice)
        if let prev, !prev.isEmpty {
            let c = history.collocations?[prev]?[key(input, candidate)] ?? 0
            if c > 0 {
                s += min(80, Int(15 * log2(Double(c + 1))))
            }
        }
        return s
    }

    func ordered<Item>(_ items: [Item], for input: String, prev: String? = nil, text: (Item) -> String?) -> [Item] {
        let scored = items.map { item in
            (item: item, score: text(item).map { score(input: input, candidate: $0, prev: prev) } ?? 0)
        }
        guard scored.contains(where: { $0.score != 0 }) else { return items }
        return scored.sorted { $0.score > $1.score }.map(\.item)
    }

    func record(input: String, candidate: String, explicit: Bool) {
        guard !input.isEmpty, !candidate.isEmpty else { return }
        let entry = key(input, candidate)
        let count = min(99, (history.counts[entry] ?? 0) + 1)
        history.counts[entry] = count
        let timestamp = now()
        timestamps[entry] = timestamp
        var rows = [Row("count", entry, String(count)), Row("seen", entry, String(timestamp))]
        if explicit {
            history.lastChoices[input] = candidate
            rejected[entry] = nil
            rows += [Row("last", input, candidate), Row("reject", entry, nil)]
            if let host {
                let scope = key(host, input)
                hostChoices[scope] = candidate
                rows.append(Row("host", scope, candidate))
            }
            rows += aliasRows(input: input, candidate: candidate)
        }
        save(rows)
    }

    func recordRejection(input: String, candidate: String) {
        guard !input.isEmpty, !candidate.isEmpty else { return }
        let entry = key(input, candidate)
        let timestamp = now()
        rejected[entry] = timestamp
        var rows = [Row("reject", entry, String(timestamp))]
        if englishTerms[input] == candidate {
            englishTerms[input] = nil
            rows.append(Row("english", input, nil))
        }
        if history.lastChoices[input] == candidate {
            history.lastChoices[input] = nil
            rows.append(Row("last", input, nil))
        }
        if let host, hostChoices[key(host, input)] == candidate {
            hostChoices[key(host, input)] = nil
            rows.append(Row("host", key(host, input), nil))
        }
        if history.phrases[input] == candidate {
            history.phrases[input] = nil
            rows.append(Row("phrase", input, nil))
        }
        save(rows)
    }

    /// 词组学习:分段选拼成的短语(键=各段拼音连写),同键打全拼时经 arrange 置顶直出
    func learnPhrase(key: String, phrase: String) {
        guard !key.isEmpty, !phrase.isEmpty else { return }
        var rows = [Row("phrase", key, phrase)]
        if history.phrases.count >= 5000, history.phrases[key] == nil,
           let victim = history.phrases.min(by: {
               (history.counts[self.key($0.key, $0.value)] ?? 0) < (history.counts[self.key($1.key, $1.value)] ?? 0)
           })?.key {
            history.phrases.removeValue(forKey: victim)
            rows.append(Row("phrase", victim, nil))
        }
        history.phrases[key] = phrase
        save(rows)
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
        let innerKey = self.key(key, word)
        var rows = [Row]()
        if inner.count >= 500, inner[innerKey] == nil,
           let victim = inner.min(by: { $0.value < $1.value })?.key {
            inner.removeValue(forKey: victim)
            rows.append(Row("pair", self.key(prev, victim), nil))
        }
        inner[innerKey] = min(99, (inner[innerKey] ?? 0) + 1)
        if dict.count >= 5000, dict[prev] == nil,
           let victim = dict.min(by: { $0.value.values.reduce(0, +) < $1.value.values.reduce(0, +) })?.key {
            for entry in dict.removeValue(forKey: victim) ?? [:] {
                rows.append(Row("pair", self.key(victim, entry.key), nil))
            }
        }
        dict[prev] = inner
        history.collocations = dict
        rows.append(Row("pair", self.key(prev, innerKey), String(inner[innerKey] ?? 0)))
        save(rows)
    }

    /// gbrain 页面可能被其他设备/agent 更新；只单调合并，不让远端把本地次数改小。
    @discardableResult
    func merge(_ remote: [String: Int]) -> Bool {
        merge(SyncState(counts: remote, lastChoices: [:], phrases: [:]))
    }

    @discardableResult
    func merge(_ remote: SyncState) -> Bool {
        var rows: [Row] = []
        for (key, value) in remote.counts {
            let capped = min(99, max(0, value))
            if capped > (history.counts[key] ?? 0) {
                history.counts[key] = capped
                rows.append(Row("count", key, String(capped)))
            }
        }
        for (input, choice) in remote.lastChoices where !input.isEmpty && !choice.isEmpty && choice.count <= 80 {
            if history.lastChoices[input] == nil {
                history.lastChoices[input] = choice
                rows.append(Row("last", input, choice))
                rows += aliasRows(input: input, candidate: choice)
            }
        }
        for (key, phrase) in remote.phrases where !key.isEmpty && !phrase.isEmpty && phrase.count <= 80 {
            if history.phrases[key] == nil {
                history.phrases[key] = phrase
                rows.append(Row("phrase", key, phrase))
            }
        }
        if !rows.isEmpty { save(rows) }
        return !rows.isEmpty
    }

    func forget(input: String, candidate: String) {
        guard !input.isEmpty, !candidate.isEmpty else { return }
        let entry = key(input, candidate)
        history.counts.removeValue(forKey: entry)
        timestamps.removeValue(forKey: entry)
        var rows: [Row] = [
            Row("count", entry, nil),
            Row("seen", entry, nil),
        ]
        if history.lastChoices[input] == candidate {
            history.lastChoices.removeValue(forKey: input)
            rows.append(Row("last", input, nil))
        }
        if let host, hostChoices[key(host, input)] == candidate {
            hostChoices.removeValue(forKey: key(host, input))
            rows.append(Row("host", key(host, input), nil))
        }
        if history.phrases[input] == candidate {
            history.phrases.removeValue(forKey: input)
            rows.append(Row("phrase", input, nil))
        }
        save(rows)
        recordRejection(input: input, candidate: candidate)
    }

    func exportJSONData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(history)
    }

    @discardableResult
    func importJSONData(_ data: Data, merge mergeExisting: Bool = true) throws -> Int {
        let decoder = JSONDecoder()
        let imported: History
        if let full = try? decoder.decode(History.self, from: data) {
            imported = full
        } else {
            let legacy = try decoder.decode([String: Int].self, from: data)
            var fallback = History()
            fallback.counts = legacy
            imported = fallback
        }
        if !mergeExisting {
            clearAll()
        }
        merge(SyncState(counts: imported.counts, lastChoices: imported.lastChoices, phrases: imported.phrases))
        if let collocations = imported.collocations {
            var dict = history.collocations ?? [:]
            var rows: [Row] = []
            for (prev, inner) in collocations {
                var target = dict[prev] ?? [:]
                for (entry, count) in inner {
                    let capped = min(99, max(0, count))
                    if capped > (target[entry] ?? 0) {
                        target[entry] = capped
                        rows.append(Row("pair", key(prev, entry), String(capped)))
                    }
                }
                dict[prev] = target
            }
            history.collocations = dict
            if !rows.isEmpty { save(rows) }
        }
        flush()
        return history.counts.count
    }

    func clearAll() {
        var rows: [Row] = []
        for k in history.counts.keys { rows.append(Row("count", k, nil)) }
        for k in history.lastChoices.keys { rows.append(Row("last", k, nil)) }
        for k in history.phrases.keys { rows.append(Row("phrase", k, nil)) }
        for k in hostChoices.keys { rows.append(Row("host", k, nil)) }
        for k in timestamps.keys { rows.append(Row("seen", k, nil)) }
        for k in rejected.keys { rows.append(Row("reject", k, nil)) }
        for (prev, inner) in history.collocations ?? [:] {
            for k in inner.keys { rows.append(Row("pair", key(prev, k), nil)) }
        }
        history = History()
        hostChoices = [:]
        timestamps = [:]
        rejected = [:]
        aliases = [:]
        englishTerms = [:]
        if !rows.isEmpty {
            save(rows)
        }
        writer.sync {
            try? JSONEncoder().encode(History()).write(to: fileURL, options: .atomic)
        }
        flush()
    }

    static func entryKey(_ input: String, _ candidate: String) -> String {
        "\(input)\u{1F}\(candidate)"
    }

    private func key(_ input: String, _ candidate: String) -> String {
        Self.entryKey(input, candidate)
    }

    private func save(_ rows: [Row]) {
        if let store { store.persist(rows); return }
        writer.async { [history, fileURL] in
            do {
                try JSONEncoder().encode(history).write(to: fileURL, options: .atomic)
            } catch {
                NSLog("Liquid: saving personal ranking failed (%ld)", (error as NSError).code)
            }
        }
    }

    func flush() {
        store?.flush()
        writer.sync {}
    }
}
