import Foundation

final class PersonalRanking {
    static let shared = PersonalRanking(fileURL: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LiquidIME/personal-ranking.json"))

    private struct History: Codable {
        var counts: [String: Int] = [:]
        var lastChoices: [String: String] = [:]
    }

    private var history = History()
    private let fileURL: URL
    private let writer = DispatchQueue(label: "com.gnawlrak.liquid.personal-ranking", qos: .utility)

    init(fileURL: URL) {
        self.fileURL = fileURL
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(History.self, from: data) {
            history = saved
        } else if let legacy = try? decoder.decode([String: Int].self, from: data) {
            history.counts = legacy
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

    func score(input: String, candidate: String) -> Int {
        guard !input.isEmpty else { return 0 }
        let count = history.counts[key(input, candidate)] ?? 0
        return (lastChoice(for: input) == candidate ? 100 : 0) + min(99, max(0, count))
    }

    func ordered<Item>(_ items: [Item], for input: String, text: (Item) -> String?) -> [Item] {
        let scored = items.map { item in
            (item: item, score: text(item).map { score(input: input, candidate: $0) } ?? 0)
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
