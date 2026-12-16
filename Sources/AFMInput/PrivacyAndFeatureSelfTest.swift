import Foundation
import IMECore
import RimeKit

enum PrivacyAndFeatureSelfTest {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message: message) }
    }

    static func run() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("liquid-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: directory, resultingItemURL: nil) }

        // 1. PrivacyGuard: 安全输入态与敏感应用黑名单
        let origSecure = PrivacyGuard.isSecureInputProvider
        let origBlacklist = PrivacyGuard.customBlockedBundleIDs
        defer {
            PrivacyGuard.isSecureInputProvider = origSecure
            PrivacyGuard.customBlockedBundleIDs = origBlacklist
        }

        PrivacyGuard.isSecureInputProvider = { true }
        try check(!PrivacyGuard.allowsContextAccess(hostBundleID: "com.apple.Notes"), "secure input allowed context")
        try check(!PrivacyGuard.allowsCloudOrLLM(hostBundleID: "com.apple.Notes"), "secure input allowed LLM")
        try check(!PrivacyGuard.allowsPersonalLearning(hostBundleID: "com.apple.Notes"), "secure input allowed learning")

        PrivacyGuard.isSecureInputProvider = { false }
        try check(!PrivacyGuard.allowsContextAccess(hostBundleID: "com.apple.Terminal"), "default terminal blacklist bypassed")
        try check(!PrivacyGuard.allowsCloudOrLLM(hostBundleID: "com.1password.1password"), "1Password blacklist bypassed")
        try check(PrivacyGuard.allowsContextAccess(hostBundleID: "com.apple.Notes"), "Notes should be allowed")
        try check(PrivacyGuard.allowsPersonalLearning(hostBundleID: "com.apple.Terminal"), "learning should work outside secure input")

        PrivacyGuard.customBlockedBundleIDs = ["com.example.SecretNotes"]
        try check(!PrivacyGuard.allowsCloudOrLLM(hostBundleID: "com.example.secretnotes"), "custom blacklist case-insensitive check failed")
        PrivacyGuard.resetCustomBlacklist()
        try check(PrivacyGuard.allowsCloudOrLLM(hostBundleID: "com.example.SecretNotes"), "resetCustomBlacklist failed")

        // 2. PersonalRanking: forget, exportJSONData, importJSONData, clearAll
        let rankFile = directory.appendingPathComponent("ranking.json")
        let ranking = PersonalRanking(fileURL: rankFile)
        ranking.record(input: "nihao", candidate: "拟好", explicit: true)
        ranking.record(input: "nihao", candidate: "你好", explicit: false)
        try check(ranking.lastChoice(for: "nihao") == "拟好", "expected lastChoice 拟好")
        ranking.forget(input: "nihao", candidate: "拟好")
        try check(ranking.lastChoice(for: "nihao") != "拟好", "forget did not clear lastChoice")
        try check(ranking.score(input: "nihao", candidate: "拟好") < 0, "forget did not penalize candidate")

        let exported = try ranking.exportJSONData()
        ranking.clearAll()
        try check(ranking.entryCount == 0, "clearAll did not empty ranking")
        let importedCount = try ranking.importJSONData(exported, merge: true)
        try check(importedCount > 0 && ranking.entryCount > 0, "importJSONData failed to restore counts")

        // 3. ICloudDriveSyncBackend: pull/push/merge 往返
        let syncDir = directory.appendingPathComponent("icloud-sync", isDirectory: true)
        let backend = ICloudDriveSyncBackend(directory: syncDir)
        let remoteSeed = PersonalRanking.SyncState(
            counts: ["cs\u{1F}测试": 5],
            lastChoices: ["cs": "测试"],
            phrases: ["ceshi": "测试"]
        )
        try check(backend.push(remoteSeed), "iCloud push failed")
        let pulled = backend.pull()
        try check(pulled?.counts["cs\u{1F}测试"] == 5 && pulled?.phrases["ceshi"] == "测试",
                  "iCloud pull mismatch: \(String(describing: pulled))")

        // 4. NameSourceStore: custom-names.txt 加载与拼音匹配
        let namesFile = directory.appendingPathComponent("custom-names.txt")
        try "# comment\n张三丰\n李四\n".write(to: namesFile, atomically: true, encoding: .utf8)
        setenv("LIQUID_CUSTOM_NAMES_PATH", namesFile.path, 1)
        setenv("LIQUID_SKIP_CONTACTS", "1", 1)
        NameSourceStore.shared.reload()
        // 等待后台加载完成
        let deadline = Date().addingTimeInterval(2.0)
        while NameSourceStore.shared.nameMatches(for: "zsf", limit: 4).isEmpty && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let nameHits = NameSourceStore.shared.nameMatches(for: "zsf", limit: 4)
        try check(nameHits.contains(where: { $0.display == "张三丰" }), "custom-names.txt match failed: \(nameHits)")

        // 5. RimeEngine: 全拼判断、方案列表、依赖自检、繁體输出、模糊音配置
        try check(RimeEngine.isFullPinyinSchema("rime_ice"), "rime_ice should be full pinyin")
        try check(!RimeEngine.isFullPinyinSchema("double_pinyin_flypy"), "double_pinyin_flypy should not be full pinyin")
        let engine = RimeEngine.shared
        let isolatedRimeDir = directory.appendingPathComponent("Rime", isDirectory: true)
        engine.prepareAndWait(userDirectory: isolatedRimeDir)
        let schemas = engine.availableSchemas()
        try check(schemas.contains(where: { $0.id == "rime_ice" }), "availableSchemas missing rime_ice: \(schemas)")
        try check(schemas.contains(where: { $0.id.hasPrefix("double_pinyin") }), "availableSchemas missing double_pinyin: \(schemas)")
        let report = engine.dependencyReport()
        try check(report.librimeLoaded, "librime should be loaded")

        let session = engine.createSession(schema: "rime_ice")
        try check(session != 0, "isolated Rime session failed")
        defer { engine.destroySession(session) }
        func typePinyin(_ text: String) -> [String] {
            engine.clear(session)
            for scalar in text.unicodeScalars {
                _ = engine.step(session, keyCode: Int32(scalar.value), mask: 0)
            }
            return engine.snapshot(session)?.candidates.map(\.text) ?? []
        }
        engine.setOption(session, "traditionalization", true)
        try check(engine.getOption(session, "traditionalization"), "traditionalization option did not enable")
        let tradCandidates = typePinyin("jianti")
        let s2tPath = URL(fileURLWithPath: report.sharedDirPath).appendingPathComponent("opencc/s2t.json").path
        if FileManager.default.fileExists(atPath: s2tPath) {
            try check(tradCandidates.contains("簡體"), "traditionalization did not output 簡體: \(tradCandidates)")
        }
        engine.setOption(session, "traditionalization", false)
        try check(!engine.getOption(session, "traditionalization"), "traditionalization option did not disable")
        let simpCandidates = typePinyin("jianti")
        try check(simpCandidates.contains("简体"), "simplification reset did not output 简体: \(simpCandidates)")

        try check(engine.setFuzzyPinyinEnabled(true, userDirectory: isolatedRimeDir, redeploy: false), "enable fuzzy failed")
        let customYamlPath = isolatedRimeDir.appendingPathComponent("rime_ice.custom.yaml")
        let enabledYaml = try String(contentsOf: customYamlPath, encoding: .utf8)
        try check(enabledYaml.contains("menu/page_size: 8") && enabledYaml.contains("fuzz/^n([aeiouv])/l$1/"),
                  "fuzzy enable yaml invalid: \(enabledYaml)")
        try check(engine.setFuzzyPinyinEnabled(false, userDirectory: isolatedRimeDir, redeploy: false), "disable fuzzy failed")
        let disabledYaml = try String(contentsOf: customYamlPath, encoding: .utf8)
        try check(disabledYaml.contains("menu/page_size: 8") && !disabledYaml.contains("fuzz/^n([aeiouv])/l$1/"),
                  "fuzzy disable yaml invalid: \(disabledYaml)")

        let deps = DependencyChecker.check()
        try check(deps.rime.librimeLoaded && deps.hasCharMeta && deps.hasLexicon && deps.hasCoreMLModel,
                  "DependencyChecker reported missing bundled resources: \(deps.summaryText)")

        // 6. UserPrefs: 按应用记忆中英文
        let origPerApp = UserPrefs.perAppModeEnabled
        defer {
            UserPrefs.perAppModeEnabled = origPerApp
            UserPrefs.clearPerAppAsciiOverrides()
        }
        UserPrefs.perAppModeEnabled = true
        UserPrefs.clearPerAppAsciiOverrides()
        try check(UserPrefs.preferredAsciiMode(for: "com.apple.Terminal") == true, "Terminal should default to English")
        try check(UserPrefs.preferredAsciiMode(for: "com.apple.Notes") == false, "Notes should default to Chinese")
        UserPrefs.recordAppAsciiMode(true, for: "com.apple.Notes")
        try check(UserPrefs.preferredAsciiMode(for: "com.apple.Notes") == true, "per-app override did not persist")

        print("PASS privacy guard, personal ranking maintenance, iCloud sync, custom names, schema check, per-app mode")
    }
}
