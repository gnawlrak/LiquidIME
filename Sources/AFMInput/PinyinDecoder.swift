import Foundation

struct PinyinIntent {
    let syllables: [Substring]
    let abbreviated: Bool
    let input: String

    init(_ preedit: String) {
        syllables = preedit.split { $0 == " " || $0 == "'" }
        input = syllables.joined()
        abbreviated = syllables.contains { part in
            (part.count == 1 && !["a", "o", "e"].contains(part)) || ["zh", "ch", "sh"].contains(part)
        }
    }

    var needsPool: Bool { input.count >= 2 && input.count <= 16 && abbreviated }
    var needsSentence: Bool { syllables.count >= 6 && !abbreviated }
}

final class PinyinDecoder {
    static let shared = PinyinDecoder()
    private struct Edge {
        let text: String
        let score: Double
        let edits: Int
        let english: Bool
        let segments: [String]
    }
    private struct Path {
        let text: String
        let score: Double
        let edits: Int
        let mixed: Bool
        let segments: [String]
    }
    private var index = [String: [Edge]]()
    private var fullIndex = [String: [Edge]]()
    private var readings = [String: Set<String>]()
    private var english = [String: String]()
    private var weights: [String: Double] = [:]
    private let neighbors = Array("qwertyuiop asdfghjkl zxcvbnm").enumerated().reduce(into: [Character: [Character]]()) { map, item in
        let rows = [Array("qwertyuiop"), Array("asdfghjkl"), Array("zxcvbnm")]
        guard let row = rows.firstIndex(where: { $0.contains(item.element) }),
              let col = rows[row].firstIndex(of: item.element) else { return }
        for other in rows.indices where abs(other - row) <= 1 {
            for pos in rows[other].indices where abs(pos - col) <= 1 && rows[other][pos] != item.element {
                map[item.element, default: []].append(rows[other][pos])
            }
        }
    }

    private init() {
        let override = ProcessInfo.processInfo.environment["LIQUID_LEXICON_PATH"]
        let url = override.map { URL(fileURLWithPath: $0) }
            ?? Bundle.main.url(forResource: "lexicon", withExtension: "tsv")
        guard let url,
              let source = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in source.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            guard fields.count == 3, let weight = Double(fields[2]) else { continue }
            let parts = fields[1].split(separator: " ")
            let text = String(fields[0])
            let full = parts.joined()
            let score = log(max(1, weight))
                + (text.count >= 2 ? 8.0 * log2(Double(text.count)) - 48.0 : -48.0)
            weights[text] = max(weights[text] ?? 0, weight)
            let edge = Edge(text: text, score: score, edits: 0, english: false, segments: parts.map(String.init))
            index[full, default: []].append(edge)
            fullIndex[full, default: []].append(edge)
            if parts.count == 1 { readings[text, default: []].insert(full) }
            guard parts.count >= 2 else {
                let initial = String(parts[0].prefix(1))
                if !["a", "o", "e"].contains(initial), (index[initial]?.count ?? 0) < 24 {
                    index[initial, default: []].append(
                        Edge(text: text, score: score - 2.2, edits: 0, english: false, segments: [initial]))
                }
                continue
            }
            let initials = String(parts.compactMap(\.first))
            if initials != full, (index[initials]?.count ?? 0) < 24 {
                index[initials, default: []].append(Edge(
                    text: text, score: score - Double(parts.count) * 1.6, edits: 0, english: false,
                    segments: parts.map { String($0.prefix(1)) }))
            }
            if parts.count <= 4, weight >= 50_000 {
                for mask in 1..<((1 << parts.count) - 1) {
                    var variant = ""
                    var segments = [String]()
                    var abbreviated = 0
                    for (offset, part) in parts.enumerated() {
                        if mask & (1 << offset) != 0 {
                            variant.append(part.first!)
                            segments.append(String(part.prefix(1)))
                            abbreviated += 1
                        } else {
                            variant += part
                            segments.append(String(part))
                        }
                    }
                    guard variant != full, variant != initials, variant.count >= 2 else { continue }
                    index[variant, default: []].append(
                        Edge(text: text, score: score - Double(abbreviated) * 0.9,
                             edits: 0, english: false, segments: segments))
                }
            }
        }
        for key in Array(index.keys) where (index[key]?.count ?? 0) > 1 {
            let edges = index[key] ?? []
            var seen = Set<String>()
            let sorted = edges.sorted {
                $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score
            }.filter { seen.insert($0.text).inserted }
            index[key] = Array(sorted.prefix(key.count == 1 ? 24 : 48))
        }
        for key in Array(fullIndex.keys) where (fullIndex[key]?.count ?? 0) > 1 {
            var seen = Set<String>()
            let sorted = fullIndex[key]!.sorted {
                $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score
            }.filter { seen.insert($0.text).inserted }
            fullIndex[key] = Array(sorted.prefix(12))
        }
        for word in [
            "AI", "AirPods", "Alipay", "Anthropic", "Android", "API", "App", "Apple", "AWS",
            "Azure", "Bilibili", "Bluetooth", "Chrome", "ChatGPT", "Claude", "Cloudflare",
            "Codex", "Copilot", "CoreML", "CPU", "DeepSeek", "DingTalk", "Discord", "Docker",
            "Excel", "Figma", "Finder", "Feishu", "Gemini", "Git", "GitHub", "Google", "GPT",
            "GPU", "Homebrew", "iOS", "iPad", "iPhone", "Java", "JavaScript", "JD", "JSON",
            "Kubernetes", "Lark", "Linear", "Linux", "Liquid", "LLM", "Mac", "macOS",
            "Mference", "Microsoft", "MongoDB", "MySQL", "Netflix", "Notion", "Obsidian",
            "OpenAI", "PDF", "Photoshop", "PostgreSQL", "PowerPoint", "Python", "RAM", "Redis",
            "Rime", "Safari", "Slack", "Spotify", "SQL", "SSD", "Swift", "SwiftUI", "Taobao",
            "Teams", "Telegram", "Terminal", "TypeScript", "Ubuntu", "USB", "UX", "UI", "Vercel",
            "VSCode", "WeChat", "Weibo", "WiFi", "Windows", "Word", "Xcode", "YouTube", "Zoom",
            "gbrain"
        ] {
            english[word.lowercased()] = word
        }
    }

    func warmup() { NeuralRanker.shared.warmup() }

    func isMixedEnglish(_ text: String) -> Bool {
        let hasLatin = text.unicodeScalars.contains { (65...90).contains($0.value) || (97...122).contains($0.value) }
        let hasCJK = text.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
        return hasLatin && hasCJK
    }

    func shouldLead(_ candidate: String, over current: String?) -> Bool {
        if isMixedEnglish(candidate), let current, !isMixedEnglish(current) { return true }
        guard let weight = weights[candidate], weight >= 15000 else { return false }
        let existingWeight = current.flatMap { weights[$0] } ?? 0
        return existingWeight < 5000 && weight >= max(20000, existingWeight * 4)
    }

    private func corrections(_ spelling: String, preference: [String: Double]) -> [Edge] {
        let letters = Array(spelling)
        guard (4...24).contains(letters.count) else { return [] }
        var found = [String: Edge]()
        func collect(_ key: String, cost: Double) {
            guard let hits = fullIndex[key] else { return }
            for hit in hits.prefix(4) where hit.text.count > 1 && hit.text.count < key.count {
                let score = hit.score - cost + (preference[key] ?? 0)
                if score > (found[hit.text]?.score ?? -.infinity) {
                    found[hit.text] = Edge(
                        text: hit.text, score: score, edits: 1, english: false,
                        segments: hit.segments)
                }
            }
        }
        for offset in letters.indices {
            var edited = letters
            if offset > 0, letters[offset] != letters[offset - 1] {
                edited.swapAt(offset, offset - 1)
                collect(String(edited), cost: 1.0)
                edited = letters
            }
            edited.remove(at: offset)
            collect(String(edited), cost: 1.5)
            edited = letters
            for letter in neighbors[letters[offset]] ?? [] {
                edited[offset] = letter
                collect(String(edited), cost: 1.6)
            }
        }
        for offset in 0...letters.count {
            for letter in "abcdefghijklmnopqrstuvwxyz" {
                var edited = letters
                edited.insert(letter, at: offset)
                collect(String(edited), cost: 1.5)
            }
        }
        return Array(found.values.sorted { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }.prefix(5))
    }

    func alternatives(input: String, context: String, existing: [String], learned: [String] = [],
                      terms: [String: String] = [:], useModel: Bool = true) -> [String] {
        guard (2...64).contains(input.utf8.count), input.utf8.allSatisfy({ (97...122).contains($0) }) else { return [] }
        let letters = Array(input)
        var paths = [[Path]](repeating: [], count: letters.count + 1)
        paths[0] = [Path(text: "", score: 0, edits: 0, mixed: false, segments: [])]
        func prune(_ list: [Path], limit: Int = 24) -> [Path] {
            var seen = Set<String>()
            return Array(list.sorted { $0.score == $1.score ? $0.text < $1.text : $0.score > $1.score }
                .filter { seen.insert($0.text).inserted }.prefix(limit))
        }
        let correction = corrections(input, preference: [:])
        for start in letters.indices where !paths[start].isEmpty {
            if Task.isCancelled { return [] }
            let beam = prune(paths[start])
            var key = ""
            for end in (start + 1)...min(letters.count, start + 30) {
                key.append(letters[end - 1])
                let limit = key.count == 1 ? 16 : (key.count <= 5 ? 6 : 4)
                var choices = Array((index[key] ?? []).prefix(limit))
                if let fullChoices = fullIndex[key], choices.count < limit {
                    var existing = Set(choices.map(\.text))
                    for choice in fullChoices where choices.count < limit && existing.insert(choice.text).inserted {
                        choices.append(choice)
                    }
                }
                if let term = terms[key] ?? english[key] {
                    choices.append(Edge(text: term, score: -3, edits: 0, english: true,
                                        segments: term.map(String.init)))
                }
                if start == 0 && end == letters.count { choices += correction }
                guard !choices.isEmpty else { continue }
                for path in beam {
                    for choice in choices where path.edits + choice.edits <= 1 {
                        if choice.english, let previous = path.segments.last, previous.count == 1 {
                            // 「xiu g + ai → 修改AI」这类把 gai 拆成声母 g + 英文 AI 的假混输。
                            continue
                        }
                        paths[end].append(Path(text: path.text + choice.text, score: path.score + choice.score,
                                               edits: path.edits + choice.edits, mixed: path.mixed || choice.english,
                                               segments: path.segments + choice.segments))
                    }
                }
                if paths[end].count > 64 { paths[end] = prune(paths[end]) }
            }
        }
        let known = Set(existing)
        let options = prune(paths[letters.count], limit: 12)
            .filter { !known.contains($0.text) && $0.text.count >= 2 }
        if ProcessInfo.processInfo.environment["LIQUID_DECODER_TRACE"] == "1" {
            for option in options {
                fputs(String(format: "%7.2f %@\n", option.score, option.text), stderr)
            }
        }
        let chinese = Array(options.filter {
            !$0.mixed && $0.segments.count == $0.text.count
        }.prefix(8))
        let scores = useModel && chinese.count > 1
            ? NeuralRanker.shared.scores(
                input: input, context: context,
                candidates: chinese.map(\.text), segments: chinese.map(\.segments))
            : nil
        var rescored = Dictionary(uniqueKeysWithValues: options.map { ($0.text, $0.score) })
        if let scores {
            for (item, score) in zip(chinese, scores) { rescored[item.text, default: 0] += min(3, max(-3, score)) * 0.65 }
        }
        let sorted = options.sorted { rescored[$0.text]! > rescored[$1.text]! }
        var result = learned.filter { !known.contains($0) }
        for choice in sorted where !result.contains(choice.text) { result.append(choice.text) }
        return Array(result.prefix(3))
    }
}
