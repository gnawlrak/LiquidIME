import Foundation

enum PreferenceSelfTest {
    private struct Failure: LocalizedError {
        var errorDescription: String? { message }
        let message: String
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("liquid-preferences-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacyFile = directory.appendingPathComponent("legacy.json")
        try JSONEncoder().encode(["nh\u{1F}你好": 99]).write(to: legacyFile, options: .atomic)
        let legacy = PersonalRanking(fileURL: legacyFile)
        try check(legacy.snapshot == ["nh\u{1F}你好": 99], "legacy counts not migrated")
        legacy.flush()
        try check(FileManager.default.fileExists(
            atPath: directory.appendingPathComponent("legacy.sqlite3").path), "SQLite store missing")

        try JSONEncoder().encode(["nh\u{1F}你好": 1]).write(to: legacyFile, options: .atomic)
        let reopened = PersonalRanking(fileURL: legacyFile)
        try check(reopened.snapshot["nh\u{1F}你好"] == 99, "SQLite reload fell back to JSON")

        var clock = 1_800_000_000.0
        let file = directory.appendingPathComponent("learning.json")
        let ranking = PersonalRanking(fileURL: file, now: { clock })
        ranking.setHost("com.example.editor")
        ranking.record(input: "biyuan", candidate: "闭源", explicit: true)
        ranking.record(input: "wangxiaoming", candidate: "王小明", explicit: true)
        ranking.record(input: "liquid", candidate: "Liquid", explicit: true)
        ranking.setHost("com.example.maps")
        ranking.record(input: "biyuan", candidate: "闭园", explicit: true)
        ranking.flush()

        let reloaded = PersonalRanking(fileURL: file, now: { clock })
        reloaded.setHost("com.example.editor")
        try check(reloaded.lastChoice(for: "biyuan") == "闭源", "application choice not restored")
        reloaded.setHost("com.example.maps")
        try check(reloaded.lastChoice(for: "biyuan") == "闭园", "choices leaked across applications")
        try check(reloaded.suggestions(for: "wxm", limit: 3).contains("王小明"), "initials alias missing")
        try check(reloaded.suggestions(for: "wangxiaoming", limit: 3).contains("王小明"), "full alias missing")
        try check(reloaded.englishTerms["liquid"] == "Liquid", "English term missing")
        // 英文词条要同时进别名表:回车上屏过两次的专有名词(hermes 类)直打能上候选首位
        try check(reloaded.suggestions(for: "liquid", limit: 3).contains("Liquid"),
                  "English term missing from aliases")

        reloaded.setHost(nil)
        reloaded.record(input: "nihao", candidate: "拟好", explicit: true)
        let before = Double(reloaded.score(input: "nihao", candidate: "拟好"))
        clock += 60 * 86400
        let decayed = Double(reloaded.score(input: "nihao", candidate: "拟好"))
        try check(decayed < before && decayed > 0, "recency decay not applied")
        reloaded.recordRejection(input: "nihao", candidate: "拟好")
        try check(reloaded.score(input: "nihao", candidate: "拟好") < 0, "rejection did not demote")
        reloaded.record(input: "nihao", candidate: "拟好", explicit: true)
        try check(reloaded.score(input: "nihao", candidate: "拟好") > 0, "explicit selection did not recover")

        let v1 = #"{"version":1,"updatedAt":"x","counts":{"nh\u001f你好":2}}"#
        try check(GbrianSync.parseHabits(v1)?["nh\u{1F}你好"] == 2, "gbrain v1 rejected")
        try check(GbrianSync.parseHabits("not json") == nil, "malformed gbrain page accepted")
        let state = PersonalRanking.SyncState(
            counts: ["nh\u{1F}你好": 3],
            lastChoices: ["nh": "你好"],
            phrases: ["nihao": "你好"])
        _ = reloaded.merge(state)
        try check(reloaded.lastChoice(for: "nh") == "你好", "remote personal phrase not imported")
        try check(reloaded.suggestions(for: "nh", limit: 3).contains("你好"), "remote alias not rebuilt")

        // gbrain 镜像:只带 top N、确定性;闸门:硬上限与增量上限拦截,缩小/首次播种放行
        var big = PersonalRanking.SyncState()
        for index in 0..<3_000 {
            big.counts["k\(index)\u{1F}词\(index)"] = index % 7 + 1
            big.lastChoices["k\(index)"] = "词\(index)"
        }
        for index in 0..<2_000 {
            big.phrases["p\(index)"] = "短语\(index)"
        }
        let mirror = GbrianSync.mirror(of: big)
        try check(mirror.counts.count == GbrianSync.Mirror.maxCounts, "counts not capped")
        try check(mirror.lastChoices.count == GbrianSync.Mirror.maxLastChoices, "lastChoices not capped")
        try check(mirror.phrases.count == GbrianSync.Mirror.maxPhrases, "phrases not capped")
        try check(mirror.counts.values.allSatisfy { $0 >= 5 }, "low-count entries kept over frequent ones")
        try check(mirror.lastChoices.allSatisfy {
            (big.counts[PersonalRanking.entryKey($0.key, $0.value)] ?? 0) >= 5
        }, "rare lastChoices kept over frequent ones")
        try check(GbrianSync.mirror(of: big) == mirror, "mirror is not deterministic")

        func bytes(_ state: PersonalRanking.SyncState) -> Int {
            GbrianSync.pageContent(for: state, updatedAt: Date(timeIntervalSince1970: 0))?.utf8.count ?? 0
        }
        let empty = PersonalRanking.SyncState()
        let tiny = PersonalRanking.SyncState(counts: ["a\u{1F}啊": 1])
        try check(GbrianSync.gate(outgoing: mirror, outgoingBytes: bytes(mirror), remote: empty, remoteBytes: 0) == nil,
                  "first seed blocked")
        try check(GbrianSync.gate(outgoing: mirror, outgoingBytes: bytes(mirror), remote: big, remoteBytes: bytes(big)) == nil,
                  "shrinking the page blocked")
        try check(GbrianSync.gate(outgoing: mirror, outgoingBytes: bytes(mirror), remote: mirror, remoteBytes: bytes(mirror)) == nil,
                  "unchanged page blocked")
        let oversized = PersonalRanking.SyncState(counts: Dictionary(
            uniqueKeysWithValues: (0...GbrianSync.Gate.maxEntries).map { ("k\($0)\u{1F}词", 1) }))
        try check(GbrianSync.gate(outgoing: oversized, outgoingBytes: bytes(oversized), remote: empty, remoteBytes: 0) != nil,
                  "hard entry cap not enforced")
        try check(GbrianSync.gate(outgoing: tiny, outgoingBytes: GbrianSync.Gate.maxBytes + 1, remote: empty, remoteBytes: 0) != nil,
                  "hard byte cap not enforced")
        let remote = PersonalRanking.SyncState(counts: Dictionary(
            uniqueKeysWithValues: (0..<1_000).map { ("r\($0)\u{1F}词", 1) }))
        var plus999 = remote
        for index in 0..<999 { plus999.counts["n\(index)\u{1F}词"] = 1 }
        try check(GbrianSync.gate(outgoing: plus999, outgoingBytes: bytes(plus999), remote: remote, remoteBytes: bytes(remote)) == nil,
                  "modest growth blocked")
        var plus1001 = plus999
        plus1001.counts["x0\u{1F}词"] = 1
        plus1001.counts["x1\u{1F}词"] = 1
        try check(GbrianSync.gate(outgoing: plus1001, outgoingBytes: bytes(plus1001), remote: remote, remoteBytes: bytes(remote)) != nil,
                  "entry growth not blocked")
        try check(GbrianSync.gate(outgoing: plus999, outgoingBytes: bytes(remote) + GbrianSync.Gate.maxGrowthBytes + 1,
                                  remote: remote, remoteBytes: bytes(remote)) != nil,
                  "byte growth not blocked")

        try check(GbrianSync.parseState(#"{"version":3,"updatedAt":"x","counts":{"nh\u001f你好":2}}"#)?.counts["nh\u{1F}你好"] == 2,
                  "gbrain v3 rejected")
        try check(GbrianSync.parseState(#"{"version":4,"updatedAt":"x","counts":{}}"#) == nil,
                  "unknown gbrain version accepted")
        guard let page = GbrianSync.pageContent(for: mirror, updatedAt: Date(timeIntervalSince1970: 0)) else {
            throw Failure(message: "mirror page failed to encode")
        }
        try check(GbrianSync.parseState(page) == mirror, "mirror page does not round-trip")
        print("PASS preference migration, host affinity, aliases, decay, correction, gbrain mirror/gate")
    }
}
