import CRime
import Foundation

public struct RimeCandidate: Equatable, Sendable {
    public let text: String
    public let comment: String?

    public init(text: String, comment: String?) {
        self.text = text
        self.comment = comment
    }
}

public struct RimeSnapshot: Equatable, Sendable {
    public let preedit: String
    public let cursorPosition: Int
    public let selectionStart: Int
    public let selectionEnd: Int
    public let candidates: [RimeCandidate]
    public let highlighted: Int
    public let page: Int
    public let isLastPage: Bool
    public let commitPreview: String?
    public let isAsciiMode: Bool
    public let isComposing: Bool

    public init(
        preedit: String,
        cursorPosition: Int,
        selectionStart: Int = 0,
        selectionEnd: Int = 0,
        candidates: [RimeCandidate],
        highlighted: Int,
        page: Int,
        isLastPage: Bool,
        commitPreview: String?,
        isAsciiMode: Bool,
        isComposing: Bool
    ) {
        self.preedit = preedit
        self.cursorPosition = cursorPosition
        self.selectionStart = selectionStart
        self.selectionEnd = selectionEnd
        self.candidates = candidates
        self.highlighted = highlighted
        self.page = page
        self.isLastPage = isLastPage
        self.commitPreview = commitPreview
        self.isAsciiMode = isAsciiMode
        self.isComposing = isComposing
    }
}

public struct RimeStep: Sendable {
    public let commit: String?
    public let snapshot: RimeSnapshot?
    public let handled: Bool

    public init(commit: String?, snapshot: RimeSnapshot?, handled: Bool = true) {
        self.commit = commit
        self.snapshot = snapshot
        self.handled = handled
    }
}

public struct RimeSchemaInfo: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct RimeDependencyReport: Equatable, Sendable {
    public let librimeLoaded: Bool
    public let sharedDefaultYamlExists: Bool
    public let userDirWritable: Bool
    public let sharedDirPath: String
    public let userDirPath: String

    public var isHealthy: Bool {
        librimeLoaded && sharedDefaultYamlExists && userDirWritable
    }
}

public final class RimeEngine: @unchecked Sendable {
    public static let shared = RimeEngine()
    public static let preferredSchemaKey = "LiquidPreferredSchema"

    public static var preferredSchema: String {
        get {
            let value = UserDefaults.standard.string(forKey: preferredSchemaKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? "rime_ice" : value
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            UserDefaults.standard.set(trimmed.isEmpty ? "rime_ice" : trimmed, forKey: preferredSchemaKey)
        }
    }

    public static func isFullPinyinSchema(_ schemaID: String) -> Bool {
        let lower = schemaID.lowercased()
        if lower.isEmpty || lower == "rime_ice" { return true }
        for nonFull in ["double_pinyin", "wubi", "cangjie", "stroke", "bopomofo", "t9"] {
            if lower.contains(nonFull) { return false }
        }
        return lower.contains("pinyin")
    }

    private let queue = DispatchQueue(label: "com.gnawlrak.liquid.rime", qos: .userInitiated)
    private let stateLock = NSLock()
    private var loaded = false
    private var initialized = false
    private var ready = false

    private init() {}

    public var isReady: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return ready
    }

    public var isMaintenance: Bool {
        liquid_rime_is_maintenance()
    }

    public func prepare() {
        queue.async { [weak self] in
            self?.prepareLocked()
        }
    }

    public func prepareAndWait(userDirectory: URL? = nil) {
        queue.sync { [weak self] in
            self?.prepareLocked(userDirectory: userDirectory)
        }
    }

    private func prepareLocked(userDirectory: URL? = nil) {
        guard !initialized else { return }
        LiquidLog.write("prepare: start")
        guard let frameworks = Self.frameworkDirectory() else {
            LiquidLog.write("prepare: missing framework directory")
            return
        }

        let library = frameworks.appendingPathComponent("librime.1.dylib")
        guard FileManager.default.fileExists(atPath: library.path) else {
            LiquidLog.write("prepare: missing \(library.path)")
            return
        }
        guard liquid_rime_load(library.path) else {
            LiquidLog.write("prepare: failed to load librime")
            return
        }

        let pluginDirectory = frameworks.appendingPathComponent("rime-plugins", isDirectory: true)
        if let plugins = try? FileManager.default.contentsOfDirectory(
            at: pluginDirectory,
            includingPropertiesForKeys: nil
        ) {
            for plugin in plugins where plugin.pathExtension == "dylib" {
                if !liquid_rime_load_plugin(plugin.path) {
                    LiquidLog.write("prepare: failed to load plugin \(plugin.lastPathComponent)")
                }
            }
        }

        let userDirectory = userDirectory ?? Self.userDirectory()
        try? FileManager.default.createDirectory(at: userDirectory, withIntermediateDirectories: true)
        Self.ensureCandidatePageSize(in: userDirectory)
        let logDirectory = Self.logDirectory()
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)

        let sharedDirectory = Self.sharedDirectory()
        let prebuiltDirectory = sharedDirectory.appendingPathComponent("build", isDirectory: true)
        let prebuilt = FileManager.default.fileExists(atPath: prebuiltDirectory.path)
            ? prebuiltDirectory.path
            : nil

        guard liquid_rime_init(
            sharedDirectory.path,
            userDirectory.path,
            prebuilt,
            logDirectory.path
        ) else {
            LiquidLog.write("prepare: initialize failed")
            return
        }

        liquid_rime_set_notification_handler(rimeNotificationHandler, nil)
        LiquidLog.write("prepare: version \(liquid_rime_version().map { String(cString: $0) } ?? "unknown")")
        LiquidLog.write("prepare: shared=\(sharedDirectory.path) user=\(userDirectory.path)")

        let maintenanceStarted = liquid_rime_start_maintenance()
        if maintenanceStarted || liquid_rime_is_maintenance() {
            LiquidLog.write("prepare: joining maintenance")
            liquid_rime_join_maintenance()
        }

        stateLock.lock()
        initialized = true
        ready = !liquid_rime_is_maintenance()
        stateLock.unlock()
        LiquidLog.write("prepare: ready=\(isReady)")
    }

    public func createSession(schema: String? = nil) -> UInt {
        guard isReady else { return 0 }
        return queue.sync {
            guard isReady else { return 0 }
            let target = schema ?? Self.preferredSchema
            let session = liquid_rime_create_session()
            if session != 0 {
                if !liquid_rime_select_schema(session, target), target != "rime_ice" {
                    _ = liquid_rime_select_schema(session, "rime_ice")
                }
            }
            LiquidLog.write("session: create \(session) schema=\(target)")
            return session
        }
    }

    public func availableSchemas() -> [RimeSchemaInfo] {
        var result: [RimeSchemaInfo] = isReady ? queue.sync {
            guard isReady else { return [] }
            var list = LiquidRimeSchemaList()
            guard liquid_rime_get_schema_list(&list) else { return [] }
            defer { liquid_rime_free_schema_list(&list) }
            guard let ptr = list.list, list.size > 0 else { return [] }
            return (0..<list.size).compactMap { index in
                let item = ptr[index]
                guard let idPtr = item.schema_id else { return nil }
                let id = String(cString: idPtr)
                guard !id.isEmpty else { return nil }
                let name = item.name.map { String(cString: $0) } ?? id
                return RimeSchemaInfo(id: id, name: name.isEmpty ? id : name)
            }
        } : []
        var seen = Set(result.map(\.id))
        for directory in [Self.userDirectory(), Self.sharedDirectory()] {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let filename = file.lastPathComponent
                guard filename.hasSuffix(".schema.yaml") else { continue }
                let id = String(filename.dropLast(".schema.yaml".count))
                guard id == "rime_ice" || id.hasPrefix("double_pinyin") else { continue }
                guard seen.insert(id).inserted else { continue }
                let name = Self.parseSchemaName(at: file) ?? id
                result.append(RimeSchemaInfo(id: id, name: name))
            }
        }
        return result
    }

    private static func parseSchemaName(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var inSchema = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") || trimmed.isEmpty { continue }
            if !rawLine.hasPrefix(" ") && !rawLine.hasPrefix("\t") {
                inSchema = (trimmed == "schema:")
                continue
            }
            if inSchema, trimmed.hasPrefix("name:") {
                let value = trimmed.dropFirst("name:".count)
                    .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))) ?? ""
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    public func currentSchema(_ session: UInt) -> String? {
        guard isReady, session != 0 else { return nil }
        return queue.sync {
            guard session != 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: 128)
            guard liquid_rime_get_current_schema(session, &buffer, buffer.count) else { return nil }
            let value = String(cString: buffer)
            return value.isEmpty ? nil : value
        }
    }

    @discardableResult
    public func selectSchema(_ session: UInt, _ schemaID: String) -> Bool {
        guard isReady, session != 0 else { return false }
        var ok = queue.sync { () -> Bool in
            guard isReady, session != 0 else { return false }
            return liquid_rime_select_schema(session, schemaID)
        }
        if !ok, isReady, session != 0, ensureSchemaInUserDefaultCustom(schemaID) {
            if redeploy() {
                ok = queue.sync { liquid_rime_select_schema(session, schemaID) }
            }
        }
        if ok {
            Self.preferredSchema = schemaID
        }
        return ok
    }

    private func ensureSchemaInUserDefaultCustom(_ schemaID: String) -> Bool {
        let dir = Self.userDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("default.custom.yaml")
        let existing = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        if existing.contains("schema: \(schemaID)") { return false }

        var schemas: [String] = []
        for raw in existing.split(whereSeparator: \.isNewline) {
            let t = raw.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("- schema:") {
                let item = t.dropFirst("- schema:".count)
                    .split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first?
                    .trimmingCharacters(in: .whitespaces) ?? ""
                if !item.isEmpty, !schemas.contains(item) { schemas.append(item) }
            }
        }
        if schemas.isEmpty { schemas.append("rime_ice") }
        if !schemas.contains(schemaID) { schemas.append(schemaID) }

        let lines = ["patch:", "  schema_list:"] + schemas.map { "    - schema: \($0)" }
        let content = lines.joined(separator: "\n") + "\n"
        return (try? content.write(to: file, atomically: true, encoding: .utf8)) != nil
    }

    public struct FuzzyPair {
        public let id: String
        public let label: String
        public let lines: [String]
    }

    /// 模糊音对目录:每对两条 fuzz 规则(双向)。id 与 IMECore.UserPrefs.fuzzyPairIDs 对应;
    /// 默认开 = 前 7 对(平翘舌×3 / n-l / 前后鼻音×3),与旧版 6 行等价(旧 ([aei]) 类规则按韵母拆开)
    public static let fuzzyPairCatalog: [FuzzyPair] = [
        FuzzyPair(id: "zh", label: "zh↔z", lines: ["fuzz/^zh([aeiou])/z$1/", "fuzz/^z([aeiou])/zh$1/"]),
        FuzzyPair(id: "ch", label: "ch↔c", lines: ["fuzz/^ch([aeiou])/c$1/", "fuzz/^c([aeiou])/ch$1/"]),
        FuzzyPair(id: "sh", label: "sh↔s", lines: ["fuzz/^sh([aeiou])/s$1/", "fuzz/^s([aeiou])/sh$1/"]),
        FuzzyPair(id: "nl", label: "n↔l", lines: ["fuzz/^n([aeiouv])/l$1/", "fuzz/^l([aeiouv])/n$1/"]),
        FuzzyPair(id: "an", label: "an↔ang", lines: ["fuzz/ang$/an/", "fuzz/an$/ang/"]),
        FuzzyPair(id: "en", label: "en↔eng", lines: ["fuzz/eng$/en/", "fuzz/en$/eng/"]),
        FuzzyPair(id: "ing", label: "in↔ing", lines: ["fuzz/ing$/in/", "fuzz/in$/ing/"]),
        FuzzyPair(id: "fh", label: "f↔h", lines: ["fuzz/^f/h/", "fuzz/^h/f/"]),
        FuzzyPair(id: "rl", label: "r↔l", lines: ["fuzz/^r/l/", "fuzz/^l/r/"]),
        FuzzyPair(id: "gk", label: "g↔k", lines: ["fuzz/^g/k/", "fuzz/^k/g/"]),
        FuzzyPair(id: "wanghuang", label: "wang↔huang", lines: ["fuzz/^wang$/huang/", "fuzz/^huang$/wang/"]),
        FuzzyPair(id: "ongun", label: "ong↔un", lines: ["fuzz/ong$/un/", "fuzz/un$/ong/"]),
    ]
    /// 默认开启的模糊对(与 IMECore.UserPrefs.fuzzyPairDefaults 保持一致)
    public static let fuzzyPairDefaultIDs: [String] = ["zh", "ch", "sh", "nl", "an", "en", "ing"]

    @discardableResult
    public func setFuzzyPinyinEnabled(
        _ enabled: Bool,
        userDirectory: URL? = nil,
        redeploy shouldRedeploy: Bool = true,
        pairs selectedPairs: [String]? = nil
    ) -> Bool {
        let dir = userDirectory ?? Self.userDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("rime_ice.custom.yaml")
        let raw = (try? String(contentsOf: file, encoding: .utf8)) ?? "patch:\n  menu/page_size: 8\n"

        let beginMarker = "# liquid-fuzzy-begin"
        let endMarker = "# liquid-fuzzy-end"
        var keptLines: [String] = []
        var skippingMarked = false
        var skippingAlgebra = false
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker { skippingMarked = true; continue }
            if trimmed == endMarker { skippingMarked = false; continue }
            if skippingMarked { continue }
            if trimmed == "engine/filters/@before 0: lua_filter@*liquid_fuzzy" { continue }
            if trimmed == "speller/algebra/+:" { skippingAlgebra = true; continue }
            if skippingAlgebra {
                if trimmed.hasPrefix("- 'fuzz/") || trimmed.hasPrefix("- \"fuzz/") || trimmed.isEmpty {
                    continue
                }
                skippingAlgebra = false
            }
            keptLines.append(line)
        }
        while keptLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            keptLines.removeLast()
        }
        if keptLines.isEmpty {
            keptLines = ["patch:", "  menu/page_size: 8"]
        }
        if enabled {
            let ids = Set(selectedPairs ?? Self.fuzzyPairDefaultIDs)
            let lines = Self.fuzzyPairCatalog
                .filter { ids.contains($0.id) }
                .flatMap(\.lines)
            keptLines.append(contentsOf: [
                "  # liquid-fuzzy-begin",
                "  engine/filters/@before 0: lua_filter@*liquid_fuzzy",
            ])
            if !lines.isEmpty {
                keptLines.append("  speller/algebra/+:")
                keptLines.append(contentsOf: lines.map { "    - '\($0)'" })
            }
            keptLines.append("  # liquid-fuzzy-end")
        }
        let updated = keptLines.joined(separator: "\n") + "\n"
        guard (try? updated.write(to: file, atomically: true, encoding: .utf8)) != nil else {
            return false
        }
        if shouldRedeploy, isReady {
            return self.redeploy()
        }
        return true
    }

    public func dependencyReport() -> RimeDependencyReport {
        let fm = FileManager.default
        let shared = Self.sharedDirectory()
        let user = Self.userDirectory()
        let sharedDefault = shared.appendingPathComponent("default.yaml").path
        var isDir: ObjCBool = false
        let userExists = fm.fileExists(atPath: user.path, isDirectory: &isDir) && isDir.boolValue
        let writable = userExists && fm.isWritableFile(atPath: user.path)
        let loadedNow: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return loaded || Self.frameworkDirectory() != nil
        }()
        return RimeDependencyReport(
            librimeLoaded: loadedNow,
            sharedDefaultYamlExists: fm.fileExists(atPath: sharedDefault),
            userDirWritable: writable || !userExists,
            sharedDirPath: shared.path,
            userDirPath: user.path
        )
    }

    public func destroySession(_ session: UInt) {
        queue.async {
            liquid_rime_destroy_session(session)
        }
    }

    public func waitForPendingOperations() {
        queue.sync {}
    }

    public func step(_ session: UInt, keyCode: Int32, mask: Int32) -> RimeStep {
        guard isReady, session != 0 else {
            return RimeStep(commit: nil, snapshot: nil, handled: false)
        }
        return queue.sync {
            guard isReady, session != 0 else {
                LiquidLog.write("step: not ready ready=\(isReady) session=\(session)")
                return RimeStep(commit: nil, snapshot: nil)
            }
            let handled = liquid_rime_process_key(session, keyCode, mask)
            let commit = readCommit(session)
            let snapshot = readSnapshot(session)
            let candidates = snapshot?.candidates.map(\.text).joined(separator: "|") ?? "-"
            LiquidLog.write("step: key=\(keyCode) mask=\(mask) handled=\(handled) commit=\(commit ?? "-") preedit=\(snapshot?.preedit ?? "-") ascii=\(snapshot?.isAsciiMode ?? false) composing=\(snapshot?.isComposing ?? false) candidates=\(candidates)")
            return RimeStep(commit: commit, snapshot: snapshot, handled: handled)
        }
    }

    public func select(_ session: UInt, index: Int) -> RimeStep {
        guard isReady, session != 0 else {
            return RimeStep(commit: nil, snapshot: nil)
        }
        return queue.sync {
            guard isReady, session != 0 else {
                return RimeStep(commit: nil, snapshot: nil)
            }
            _ = liquid_rime_select_candidate(session, Int32(index))
            let commit = readCommit(session)
            let snapshot = readSnapshot(session)
            return RimeStep(commit: commit, snapshot: snapshot)
        }
    }

    public func changePage(_ session: UInt, backward: Bool) -> RimeStep {
        guard isReady, session != 0 else {
            return RimeStep(commit: nil, snapshot: nil)
        }
        return queue.sync {
            guard isReady, session != 0 else {
                return RimeStep(commit: nil, snapshot: nil)
            }
            _ = liquid_rime_change_page(session, backward)
            let commit = readCommit(session)
            let snapshot = readSnapshot(session)
            return RimeStep(commit: commit, snapshot: snapshot)
        }
    }

    public func snapshot(_ session: UInt) -> RimeSnapshot? {
        guard isReady, session != 0 else { return nil }
        return queue.sync {
            guard isReady, session != 0 else { return nil }
            return readSnapshot(session)
        }
    }

    public struct FlatCandidate: Sendable {
        public let text: String
        public let page: Int
        public let indexInPage: Int

        public init(text: String, page: Int, indexInPage: Int) {
            self.text = text
            self.page = page
            self.indexInPage = indexInPage
        }
    }

    /// 收集当前页及后续页的候选,结束后恢复到原页(展开网格用)
    public func collectCandidates(_ session: UInt, maxPages: Int = 4) -> ([FlatCandidate], Int) {
        guard isReady, session != 0 else { return ([], 0) }
        return queue.sync {
            guard isReady, session != 0, let current = readSnapshot(session) else { return ([], 0) }
            let currentPage = current.page
            var page = currentPage
            while page > 0 {
                _ = liquid_rime_change_page(session, true)
                page -= 1
            }
            var flat: [FlatCandidate] = []
            var p = 0
            let limit = max(maxPages, currentPage + 1)
            while p < limit {
                guard let snap = readSnapshot(session) else { break }
                for (i, c) in snap.candidates.enumerated() {
                    flat.append(FlatCandidate(text: c.text, page: p, indexInPage: i))
                }
                if snap.isLastPage { break }
                _ = liquid_rime_change_page(session, false)
                p += 1
            }
            var cur = p
            while cur > currentPage {
                _ = liquid_rime_change_page(session, true)
                cur -= 1
            }
            while cur < currentPage {
                _ = liquid_rime_change_page(session, false)
                cur += 1
            }
            return (flat, currentPage)
        }
    }

    /// 从当前页导航到目标页并选中页内候选
    public func selectAt(_ session: UInt, page targetPage: Int, indexInPage: Int, currentPage: Int,
                         expectedText: String? = nil) -> RimeStep {
        guard isReady, session != 0 else {
            return RimeStep(commit: nil, snapshot: nil, handled: false)
        }
        return queue.sync {
            guard isReady, session != 0 else {
                return RimeStep(commit: nil, snapshot: nil, handled: false)
            }
            var cur = currentPage
            func move(to page: Int) {
                while cur != page {
                    let backward = cur > page
                    guard liquid_rime_change_page(session, backward) else { break }
                    cur += backward ? -1 : 1
                }
            }
            move(to: targetPage)
            if let expectedText {
                guard let snap = readSnapshot(session), snap.page == targetPage,
                      snap.candidates.indices.contains(indexInPage), snap.candidates[indexInPage].text == expectedText else {
                    move(to: currentPage)
                    return RimeStep(commit: nil, snapshot: readSnapshot(session), handled: false)
                }
            }
            let handled = liquid_rime_select_candidate(session, Int32(indexInPage))
            let commit = readCommit(session)
            return RimeStep(commit: commit, snapshot: readSnapshot(session), handled: handled)
        }
    }

    public func clear(_ session: UInt) {
        guard isReady, session != 0 else { return }
        queue.sync {
            guard session != 0 else { return }
            LiquidLog.write("rime clear session=\(session)")
            liquid_rime_clear_composition(session)
        }
    }

    public func setOption(_ session: UInt, _ name: String, _ value: Bool) {
        guard isReady, session != 0 else { return }
        queue.sync {
            guard session != 0 else { return }
            _ = liquid_rime_set_option(session, name, value)
        }
    }

    public func getInput(_ session: UInt) -> String? {
        guard isReady, session != 0 else { return nil }
        return queue.sync {
            guard session != 0, let pointer = liquid_rime_get_input(session) else { return nil }
            return String(cString: pointer)
        }
    }

    public func getOption(_ session: UInt, _ name: String) -> Bool {
        guard isReady, session != 0 else { return false }
        return queue.sync {
            guard session != 0 else { return false }
            return liquid_rime_get_option(session, name)
        }
    }

    public func getCaretPosition(_ session: UInt) -> Int {
        guard isReady, session != 0 else { return 0 }
        return queue.sync {
            guard session != 0 else { return 0 }
            return Int(liquid_rime_get_caret_pos(session))
        }
    }

    public func setCaretPosition(_ session: UInt, _ position: Int) {
        guard isReady, session != 0 else { return }
        queue.sync {
            guard session != 0 else { return }
            liquid_rime_set_caret_pos(session, Int32(position))
        }
    }

    /// 重新部署（设置页「部署」用）。会阻塞到部署完成。
    public func redeploy() -> Bool {
        guard isReady else { return false }
        return queue.sync {
            guard isReady else { return false }
            stateLock.lock()
            ready = false
            stateLock.unlock()
            defer {
                stateLock.lock()
                ready = !liquid_rime_is_maintenance()
                stateLock.unlock()
            }
            guard liquid_rime_start_maintenance() || liquid_rime_is_maintenance() else { return false }
            liquid_rime_join_maintenance()
            return true
        }
    }

    private func readCommit(_ session: UInt) -> String? {
        var commit: UnsafeMutablePointer<CChar>?
        guard liquid_rime_get_commit(session, &commit), let commit else { return nil }
        defer { liquid_rime_free_commit(commit) }
        return String(cString: commit)
    }

    private func readSnapshot(_ session: UInt) -> RimeSnapshot? {
        var context = LiquidRimeContext()
        guard liquid_rime_get_context(session, &context) else { return nil }
        defer { liquid_rime_free_context(&context) }

        var candidates: [RimeCandidate] = []
        if let list = context.candidates {
            for index in 0..<Int(context.num_candidates) {
                let item = list[index]
                let text = item.text.map { String(cString: $0) } ?? ""
                let comment = item.comment.map { String(cString: $0) }
                candidates.append(RimeCandidate(text: text, comment: comment))
            }
        }

        return RimeSnapshot(
            preedit: context.preedit.map { String(cString: $0) } ?? "",
            cursorPosition: Int(context.cursor_pos),
            selectionStart: Int(context.sel_start),
            selectionEnd: Int(context.sel_end),
            candidates: candidates,
            highlighted: Int(context.highlighted),
            page: Int(context.page_no),
            isLastPage: context.is_last_page != 0,
            commitPreview: context.commit_preview.map { String(cString: $0) },
            isAsciiMode: context.is_ascii_mode != 0,
            isComposing: context.is_composing != 0
        )
    }

    private static func frameworkDirectory() -> URL? {
        if let override = ProcessInfo.processInfo.environment["LIQUID_RIME_LIBRARY_DIR"] {
            let candidate = URL(fileURLWithPath: override, isDirectory: true)
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("librime.1.dylib").path) {
                return candidate
            }
        }
        if let frameworks = Bundle.main.privateFrameworksURL {
            let candidate = frameworks.appendingPathComponent("librime.1.dylib")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return frameworks
            }
        }
        let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Vendor/rime", isDirectory: true)
        if FileManager.default.fileExists(atPath: repository.appendingPathComponent("librime.1.dylib").path) {
            return repository
        }
        return nil
    }

    private static func sharedDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_RIME_SHARED_DIR"] {
            return URL(fileURLWithPath: override)
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("rime-shared", isDirectory: true),
           FileManager.default.fileExists(atPath: bundled.path) {
            return bundled
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Rime", isDirectory: true)
    }

    private static var appFolderName: String {
        Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime" ? "LiquidIME" : "Liquid"
    }

    private static func userDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_RIME_USER_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(appFolderName)/Rime", isDirectory: true)
    }

    /// 首次运行给 Liquid 自己的 rime_ice 加 8 个候选/页；用户已有自定义则不覆盖。
    private static func ensureCandidatePageSize(in directory: URL) {
        let file = directory.appendingPathComponent("rime_ice.custom.yaml")
        guard !FileManager.default.fileExists(atPath: file.path) else { return }
        try? "patch:\n  menu/page_size: 8\n".write(to: file, atomically: true, encoding: .utf8)
    }

    private static func logDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_RIME_LOG_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(appFolderName)", isDirectory: true)
    }

}

private let rimeNotificationHandler: @convention(c) (
    UnsafeMutableRawPointer?,
    UInt,
    UnsafePointer<CChar>?,
    UnsafePointer<CChar>?
) -> Void = { _, _, type, value in
    guard let type, let value else { return }
    fputs("rime: \(String(cString: type)) \(String(cString: value))\n", stderr)
}
