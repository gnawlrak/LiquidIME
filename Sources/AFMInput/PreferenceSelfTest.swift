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
        print("PASS preference migration, host affinity, aliases, decay, correction, gbrain compatibility")
    }
}
