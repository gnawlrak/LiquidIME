import AppKit
import CoreFoundation
import Foundation
import IMECore

struct GbrianName: Codable, Equatable {
    let display: String
    let fullKeys: [String]
    let tokens: [String]
    let initials: [String]
}

struct GbrianNameMatch: Equatable {
    let display: String
    let score: Int
    let key: String
}

/// gbrain 是本地 Postgres + MCP 服务，输入法不在按键热路径里同步调它：
/// - 人名启动/每 5 分钟异步拉取，内存索引实时匹配；
/// - 输入习惯先写 PersonalRanking（本地立即生效），3 秒防抖后异步合并到 gbrain 页面。
final class GbrianSync {
    static let shared = GbrianSync()

    private struct PersonRow: Decodable {
        let slug: String
        let title: String
    }

    private struct NameCache: Codable {
        let fetchedAt: Date
        let people: [GbrianName]
    }

    private struct HabitPayload: Codable {
        let version: Int
        let updatedAt: String
        let counts: [String: Int]
        let lastChoices: [String: String]?
        let phrases: [String: String]?
    }

    private struct ProcessResult {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private let queue = DispatchQueue(
        label: "com.gnawlrak.inputmethod.liquid.gbrain", qos: .utility)
    private let pageSlug = "liquid/ime-habits"
    private let namesMaxAge: TimeInterval = 300
    private let cacheURL: URL

    private var people: [GbrianName] = []
    private var namesLoadedAt: Date = .distantPast
    private var namesRefreshScheduled = false
    private var started = false
    private var refreshTimer: DispatchSourceTimer?
    private var pushTimer: DispatchSourceTimer?
    private var syncInFlight = false
    private var lastHabitPullAt: Date = .distantPast

    static var isEnabled: Bool {
        if let raw = ProcessInfo.processInfo.environment["LIQUID_GBRAIN_ENABLED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !raw.isEmpty {
            return raw == "1" || raw == "true" || raw == "yes" || raw == "on"
        }
        if let override = UserDefaults.standard.object(forKey: "LiquidGBrainEnabled") as? Bool {
            return override
        }
        return Bundle.main.bundleIdentifier != "com.gnawlrak.inputmethod.liquidime"
    }

    private init() {
        let folder = Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime"
            ? "LiquidIME" : "Liquid"
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(folder)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cacheURL = directory.appendingPathComponent("gbrian-names.json")
        if Self.isEnabled {
            loadCache()
        }
    }

    var nameCount: Int { people.count }

    func start() {
        guard Self.isEnabled, !started else { return }
        started = true
        refreshNamesIfNeeded()
        lastHabitPullAt = Date()
        queue.async { [weak self] in self?.syncHabitsNow() }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 300, repeating: 300, leeway: .seconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.refreshNamesNow()
            self.syncHabitsNow()
        }
        timer.resume()
        refreshTimer = timer
    }

    func refreshNames(force: Bool = false) {
        guard Self.isEnabled else { return }
        if !force, Date().timeIntervalSince(namesLoadedAt) < namesMaxAge { return }
        guard !namesRefreshScheduled else { return }
        namesRefreshScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.refreshNamesNow()
            DispatchQueue.main.async { self.namesRefreshScheduled = false }
        }
    }

    func nameMatches(for preedit: String, limit: Int = 4) -> [GbrianNameMatch] {
        guard Self.isEnabled else { return [] }
        let input = Self.normalizeInput(preedit)
        guard input.count >= 2 else { return [] }
        return Self.match(input: input, people: visiblePeople, limit: limit)
    }

    /// 人名联想:输入串与 gbrain 人名的匹配分两档——
    /// exact = 「全拼 key」(精确=1000)或「全部首字母」(精确=900)完整命中,置顶显示;
    /// mixed = 混拼(全拼前缀/首字母前缀,600-899 分),追加在词候选之后,不顶掉正常打字。
    /// 前缀噪声靠位置控制:混拼命中排在候选尾部,看见了才选。
    func nameMatchesForTyping(for preedit: String) -> (exact: [GbrianNameMatch], mixed: [GbrianNameMatch]) {
        guard Self.isEnabled else { return ([], []) }
        let input = Self.normalizeInput(preedit)
        guard input.count >= 2, !people.isEmpty else { return ([], []) }
        let all = Self.match(input: input, people: visiblePeople, limit: 4)
        let exact = all.filter { $0.score >= 900 }
        let mixed = input.count >= 3 ? Array(all.filter { $0.score < 900 }.prefix(2)) : []
        return (exact, mixed)
    }

    func recordSelection(input: String, candidate: String) {
        guard Self.isEnabled, !input.isEmpty, !candidate.isEmpty else { return }
        start()
        DispatchQueue.main.async { [weak self] in
            self?.scheduleHabitSync()
        }
    }

    private func scheduleHabitSync() {
        pushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 3)
        timer.setEventHandler { [weak self] in
            timer.cancel()
            self?.pushTimer = nil
            self?.queue.async { self?.syncHabitsNow() }
        }
        timer.resume()
        pushTimer = timer
    }

    // MARK: - 人名

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL),
              let cache = try? JSONDecoder().decode(NameCache.self, from: data) else {
            return
        }
        people = cache.people
        namesLoadedAt = cache.fetchedAt
    }

    private func saveCache() {
        let cache = NameCache(fetchedAt: namesLoadedAt, people: people)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: cacheURL, options: .atomic)
    }

    func refreshNamesIfNeeded() {
        guard Self.isEnabled else { return }
        if Date().timeIntervalSince(namesLoadedAt) < namesMaxAge { return }
        refreshNames(force: true)
    }

    func pullHabitsIfNeeded() {
        guard Self.isEnabled else { return }
        guard Date().timeIntervalSince(lastHabitPullAt) >= 60 else { return }
        lastHabitPullAt = Date()
        queue.async { [weak self] in self?.syncHabitsNow() }
    }

    private func refreshNamesNow() {
        guard let result = Self.runGBrain(
            ["list", "--type", "person", "--limit", "500", "--json"], timeout: 20),
            result.status == 0,
            let rows = try? JSONDecoder().decode([PersonRow].self, from: result.stdout)
        else { return }

        var seen = Set<String>()
        let parsed = rows.compactMap(Self.person(from:)).filter {
            seen.insert($0.display).inserted
        }
        guard !parsed.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.people = parsed
            self.namesLoadedAt = Date()
            self.saveCache()
            DebugLog.log("Gbrian 人名 \(parsed.count) 条")
        }
    }

    static func buildNameEntry(display rawDisplay: String) -> GbrianName? {
        let display = cleanName(rawDisplay)
        guard display.count >= 2, display.count <= 24 else { return nil }
        let parts = pinyinParts(display)
        guard !parts.fullKeys.isEmpty else { return nil }
        return GbrianName(
            display: display, fullKeys: parts.fullKeys,
            tokens: parts.tokens, initials: parts.initials)
    }

    static func matchNames(preedit: String, people: [GbrianName], limit: Int) -> [GbrianNameMatch] {
        let input = normalizeInput(preedit)
        guard !input.isEmpty, !people.isEmpty else { return [] }
        return match(input: input, people: people, limit: limit)
    }

    private static func person(from row: PersonRow) -> GbrianName? {
        buildNameEntry(display: row.title)
    }

    private static func cleanName(_ title: String) -> String {
        let allowed = CharacterSet.letters
            .union(.decimalDigits)
            .union(CharacterSet(charactersIn: " ·-_.()（）"))
        var scalars = String.UnicodeScalarView()
        for scalar in title.unicodeScalars
            where allowed.contains(scalar) && !CharacterSet.nonBaseCharacters.contains(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct PinyinParts {
        var fullKeys: [String]
        var tokens: [String]
        var initials: [String]
    }

    private static func pinyinParts(_ display: String) -> PinyinParts {
        var cjkRuns: [String] = []
        var latinRuns: [String] = []
        var current = ""
        var currentIsCJK: Bool?

        func flush() {
            guard !current.isEmpty, let isCJK = currentIsCJK else { return }
            if isCJK {
                cjkRuns.append(current)
            } else {
                latinRuns.append(current)
            }
            current = ""
        }

        for character in display {
            let isCJK = character.unicodeScalars.contains(where: isCJK)
            if currentIsCJK != isCJK {
                flush()
                currentIsCJK = isCJK
            }
            current.append(character)
        }
        flush()

        var cjkTokens: [String] = []
        var latinTokens: [String] = []
        for run in cjkRuns {
            let latin = NSMutableString(string: run)
            CFStringTransform(latin, nil, kCFStringTransformMandarinLatin, false)
            CFStringTransform(latin, nil, kCFStringTransformStripDiacritics, false)
            cjkTokens.append(contentsOf: tokens(in: String(latin)))
        }
        for run in latinRuns {
            latinTokens.append(contentsOf: tokens(in: run))
        }

        let allTokens = cjkTokens + latinTokens
        var fullKeys = Set<String>()
        var tokenKeys = Set<String>()
        var initials = Set<String>()

        let combined = allTokens.joined()
        if combined.count >= 2 { fullKeys.insert(combined) }
        let cjkJoined = cjkTokens.joined()
        if cjkJoined.count >= 2 { fullKeys.insert(cjkJoined) }
        let latinJoined = latinTokens.joined()
        if latinJoined.count >= 2 { fullKeys.insert(latinJoined) }

        for token in allTokens where token.count >= 2 {
            tokenKeys.insert(token)
        }
        let cjkInitials = cjkTokens.compactMap { $0.first }.map(String.init).joined()
        if cjkInitials.count >= 2 { initials.insert(cjkInitials) }
        let allInitials = allTokens.compactMap { $0.first }.map(String.init).joined()
        if allInitials.count >= 2 { initials.insert(allInitials) }

        return PinyinParts(
            fullKeys: Array(fullKeys).sorted(),
            tokens: Array(tokenKeys).sorted(),
            initials: Array(initials).sorted())
    }

    private static func tokens(in value: String) -> [String] {
        value.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    /// 排除英文名开关:display 不含 CJK 字符 = 纯拉丁名(如 Tom),开时从人名匹配里滤除;
    /// 中英混合名(如 Tony 陈)不受影响。现读现判,设置窗口拨动立即生效
    private var visiblePeople: [GbrianName] {
        guard UserPrefs.excludeEnglishNames else { return people }
        return people.filter { person in
            person.display.unicodeScalars.contains { Self.isCJK($0) }
        }
    }

    private static func normalizeInput(_ value: String) -> String {
        value.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func match(
        input: String, people: [GbrianName], limit: Int = 4
    ) -> [GbrianNameMatch] {
        var best: [String: GbrianNameMatch] = [:]
        for person in people {
            var personBest = 0
            var matchedKey = ""

            for key in person.fullKeys {
                if key == input {
                    if 1000 > personBest {
                        personBest = 1000
                        matchedKey = key
                    }
                } else if key.hasPrefix(input), input.count >= 2 {
                    let score = 800 + min(80, input.count * 4)
                    if score > personBest {
                        personBest = score
                        matchedKey = key
                    }
                }
            }
            for key in person.initials {
                if key == input {
                    if 900 > personBest {
                        personBest = 900
                        matchedKey = key
                    }
                } else if key.hasPrefix(input), input.count >= 2 {
                    let score = 650 + min(50, input.count * 4)
                    if score > personBest {
                        personBest = score
                        matchedKey = key
                    }
                }
            }
            for key in person.tokens {
                if key == input {
                    if 720 > personBest {
                        personBest = 720
                        matchedKey = key
                    }
                } else if key.hasPrefix(input), input.count >= 3 {
                    let score = 600 + min(40, input.count * 4)
                    if score > personBest {
                        personBest = score
                        matchedKey = key
                    }
                }
            }

            guard personBest > 0 else { continue }
            let match = GbrianNameMatch(
                display: person.display, score: personBest, key: matchedKey)
            if let existing = best[person.display], existing.score >= match.score { continue }
            best[person.display] = match
        }
        return best.values.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.display.count != $1.display.count {
                return $0.display.count < $1.display.count
            }
            return $0.display < $1.display
        }.prefix(limit).map { $0 }
    }

    // MARK: - 输入习惯

    private func syncHabitsNow() {
        guard !syncInFlight else { return }
        syncInFlight = true
        defer { syncInFlight = false }

        let local = DispatchQueue.main.sync { PersonalRanking.shared.syncState }
        guard let remote = fetchRemoteHabits() else { return }
        let merged = Self.merge(local, remote)
        if merged != remote, !putHabits(merged) {
            DebugLog.log("Gbrian 习惯写入失败 local=\(local.counts.count) remote=\(remote.counts.count)")
            return
        }
        if merged != local {
            DispatchQueue.main.async { _ = PersonalRanking.shared.merge(merged) }
        }
        DebugLog.log("Gbrian 习惯同步 local=\(local.counts.count) remote=\(remote.counts.count) merged=\(merged.counts.count)")
    }

    private func fetchRemoteHabits() -> PersonalRanking.SyncState? {
        guard let result = Self.runGBrain(
            ["get", pageSlug, "--content-only"], timeout: 15) else { return nil }
        let output = String(data: result.stdout, encoding: .utf8) ?? ""
        if output.contains("page_not_found") { return PersonalRanking.SyncState() }
        guard result.status == 0 else { return nil }
        return Self.parseState(output)
    }

    private func putHabits(_ state: PersonalRanking.SyncState) -> Bool {
        guard !state.isEmpty else { return true }
        let payload = HabitPayload(
            version: 2,
            updatedAt: ISO8601DateFormatter().string(from: Date()),
            counts: state.counts,
            lastChoices: state.lastChoices,
            phrases: state.phrases)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8) else { return false }
        let content = """
        ---
        type: note
        title: Liquid IME Habits
        ---

        # Liquid IME Habits

        由 Liquid 输入法自动同步。这里记录累计次数、最近选择和个人短语，用于跨设备恢复个人调频。
        不要手动编辑 JSON 块；下一次同步会合并并重写它。

        ```json
        \(json)
        ```
        """
        guard let result = Self.runGBrain(
            ["put", pageSlug, "--force", "--content-origin", "inferred",
             "--reason", "Liquid IME habit sync"],
            stdin: content, timeout: 20) else { return false }
        return result.status == 0
    }

    static func parseHabits(_ text: String) -> [String: Int]? {
        parseState(text)?.counts
    }

    static func parseState(_ text: String) -> PersonalRanking.SyncState? {
        let json: String
        if let start = text.range(of: "```json"),
           let end = text.range(of: "```", range: start.upperBound..<text.endIndex) {
            json = String(text[start.upperBound..<end.lowerBound])
        } else if let start = text.firstIndex(of: "{"),
                  let end = text.lastIndex(of: "}") {
            json = String(text[start...end])
        } else {
            return nil
        }
        guard let data = json.data(using: .utf8),
              let payload = try? JSONDecoder().decode(HabitPayload.self, from: data),
              (1...2).contains(payload.version),
              payload.counts.allSatisfy({ $0.key.contains("\u{1F}") && !$0.key.contains("\0") && $0.value >= 0 }),
              (payload.lastChoices ?? [:]).allSatisfy({ !$0.key.isEmpty && $0.key.count <= 40 && !$0.value.isEmpty && $0.value.count <= 80 }),
              (payload.phrases ?? [:]).allSatisfy({ !$0.key.isEmpty && $0.key.count <= 40 && !$0.value.isEmpty && $0.value.count <= 80 }) else {
            return nil
        }
        return PersonalRanking.SyncState(
            counts: payload.counts,
            lastChoices: payload.lastChoices ?? [:],
            phrases: payload.phrases ?? [:])
    }

    private static func merge(
        _ lhs: PersonalRanking.SyncState, _ rhs: PersonalRanking.SyncState
    ) -> PersonalRanking.SyncState {
        var result = lhs
        for (key, value) in rhs.counts {
            result.counts[key] = max(result.counts[key] ?? 0, value)
        }
        for (key, value) in rhs.lastChoices where result.lastChoices[key] == nil {
            result.lastChoices[key] = value
        }
        for (key, value) in rhs.phrases where result.phrases[key] == nil {
            result.phrases[key] = value
        }
        return result
    }

    // MARK: - 子进程

    private static let gbrainURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".bun/bin/gbrain")

    private static func runGBrain(
        _ arguments: [String], stdin: String? = nil, timeout: TimeInterval = 15
    ) -> ProcessResult? {
        guard FileManager.default.isExecutableFile(atPath: gbrainURL.path) else {
            return nil
        }
        let process = Process()
        process.executableURL = gbrainURL
        process.arguments = arguments
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        environment["PATH"] = [
            "\(home)/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin",
            "/usr/bin", "/bin", "/usr/sbin", "/sbin"
        ].joined(separator: ":")
        process.environment = environment

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        var inputPipe: Pipe?
        if stdin != nil {
            let pipe = Pipe()
            process.standardInput = pipe
            inputPipe = pipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        let done = DispatchGroup()
        done.enter()
        process.terminationHandler = { _ in done.leave() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // 先并发读完三个管道再等退出；否则 500 人名单或习惯页超过 64KB 时，
        // 子进程会卡在写 stdout，父进程又卡在 waitUntilExit 直到超时。
        let io = DispatchGroup()
        var stdout = Data()
        var stderr = Data()
        io.enter()
        DispatchQueue.global(qos: .utility).async {
            stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
            io.leave()
        }
        io.enter()
        DispatchQueue.global(qos: .utility).async {
            stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
            io.leave()
        }
        if let stdin, let inputPipe {
            io.enter()
            DispatchQueue.global(qos: .utility).async {
                try? inputPipe.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
                try? inputPipe.fileHandleForWriting.close()
                io.leave()
            }
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)   // SIGTERM 失败升级 SIGKILL(bun 卡死时 2 秒宽限常常不够)
                _ = done.wait(timeout: .now() + 2)
            }
        }
        // terminationStatus 在进程仍运行时会抛 ObjC 异常且 Swift 不可捕获——曾把整个输入法
        // 进程 abort 掉(2026-12-15 崩溃 12 次)。门禁:没死透就放弃本次同步,调用方容忍 nil。
        guard !process.isRunning else {
            DebugLog.log("gbrain 同步超时且进程无法终止,放弃本次")
            return nil
        }
        guard io.wait(timeout: .now() + 3) == .success else {
            DebugLog.log("gbrain 同步管道未能收尾,放弃本次")
            return nil
        }
        return ProcessResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    // MARK: - CLI 自测

    static func debugFetchPeople() -> [GbrianName] {
        guard let result = runGBrain(
            ["list", "--type", "person", "--limit", "500", "--json"], timeout: 20),
            result.status == 0,
            let rows = try? JSONDecoder().decode([PersonRow].self, from: result.stdout)
        else { return [] }
        var seen = Set<String>()
        return rows.compactMap(person(from:)).filter { seen.insert($0.display).inserted }
    }

    static func debugMatches(_ input: String, people: [GbrianName]) -> [GbrianNameMatch] {
        match(input: normalizeInput(input), people: people, limit: 4)
    }
}
