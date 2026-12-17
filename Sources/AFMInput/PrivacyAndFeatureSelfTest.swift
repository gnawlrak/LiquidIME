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

        // 逐对开关:只开 f↔h 时只写 f/h 规则;默认集合 = 7 对,不含默认关的 f↔h / ong↔un
        try check(engine.setFuzzyPinyinEnabled(true, userDirectory: isolatedRimeDir, redeploy: false, pairs: ["fh"]),
                  "enable fh-only fuzzy failed")
        let fhYaml = try String(contentsOf: customYamlPath, encoding: .utf8)
        try check(fhYaml.contains("fuzz/^f/h/") && fhYaml.contains("fuzz/^h/f/"),
                  "fh-only yaml missing f↔h rules: \(fhYaml)")
        try check(!fhYaml.contains("fuzz/^n([aeiouv])") && !fhYaml.contains("fuzz/ong$/un/"),
                  "fh-only yaml must not contain other pairs' rules")
        try check(engine.setFuzzyPinyinEnabled(true, userDirectory: isolatedRimeDir, redeploy: false),
                  "enable default fuzzy failed")
        let defaultYaml = try String(contentsOf: customYamlPath, encoding: .utf8)
        for needle in ["fuzz/^zh([aeiou])/z$1/", "fuzz/^l([aeiouv])/n$1/", "fuzz/ing$/in/"] {
            try check(defaultYaml.contains(needle), "default fuzzy yaml missing \(needle)")
        }
        try check(!defaultYaml.contains("fuzz/^f/h/") && !defaultYaml.contains("fuzz/ong$/un/"),
                  "default fuzzy yaml must not include off-by-default pairs")
        try check(UserPrefs.fuzzyPairDefaults == Set(RimeEngine.fuzzyPairDefaultIDs),
                  "UserPrefs/RimeEngine fuzzy pair defaults disagree")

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

        // 7. SceneRouter: 5 类场景分类、开关降级与行为标志
        let origSceneRouting = UserPrefs.sceneRoutingEnabled
        defer { UserPrefs.sceneRoutingEnabled = origSceneRouting }
        UserPrefs.sceneRoutingEnabled = true
        try check(SceneRouter.scene(for: "com.apple.dt.Xcode") == .code, "Xcode should map to .code")
        try check(SceneRouter.scene(for: "com.jetbrains.intellij") == .code, "JetBrains should map to .code")
        try check(SceneRouter.scene(for: "com.tencent.xinWeChat") == .chat, "WeChat should map to .chat")
        try check(SceneRouter.scene(for: "com.apple.Notes") == .document, "Notes should map to .document")
        try check(SceneRouter.scene(for: "com.apple.Safari") == .browser, "Safari should map to .browser")
        try check(SceneRouter.scene(for: "com.example.Unknown") == .general, "Unknown should map to .general")
        try check(InputScene.code.suppressEmojiOnNormalInput && InputScene.document.suppressEmojiOnNormalInput,
                  ".code and .document should suppress emoji on normal input")
        try check(!InputScene.chat.suppressEmojiOnNormalInput, ".chat should not suppress emoji")
        try check(InputScene.code.fmHint != nil && InputScene.general.fmHint == nil, "fmHint mismatch")
        UserPrefs.sceneRoutingEnabled = false
        try check(SceneRouter.effectiveScene(for: "com.apple.dt.Xcode") == .general,
                  "effectiveScene should degrade to .general when disabled")
        UserPrefs.sceneRoutingEnabled = true

        // 8. ContextHotwordStore: 窗口/剪贴板提取、拼音命中、宿主隔离、TTL、PrivacyGuard 与敏感过滤
        let origWinHot = UserPrefs.windowHotwordsEnabled
        let origClipHot = UserPrefs.clipboardHotwordsEnabled
        defer {
            UserPrefs.windowHotwordsEnabled = origWinHot
            UserPrefs.clipboardHotwordsEnabled = origClipHot
            ContextHotwordStore.shared.clear()
        }
        UserPrefs.windowHotwordsEnabled = true
        UserPrefs.clipboardHotwordsEnabled = true
        ContextHotwordStore.shared.clear()

        let baseTime = Date()
        ContextHotwordStore.shared.ingest(
            text: "正在编辑《雾凇拼音》以及 ContextHotwordStore 模块",
            source: .window,
            hostBundleID: "com.apple.dt.Xcode",
            now: baseTime
        )
        let cjkFull = ContextHotwordStore.shared.matches(
            for: "wusongpinyin",
            hostBundleID: "com.apple.dt.Xcode",
            limit: 4,
            scene: .code,
            now: baseTime
        )
        try check(cjkFull.contains(where: { $0.display == "雾凇拼音" }), "window CJK full pinyin match failed: \(cjkFull)")
        let cjkInitials = ContextHotwordStore.shared.matches(
            for: "wspy",
            hostBundleID: "com.apple.dt.Xcode",
            limit: 4,
            scene: .code,
            now: baseTime
        )
        try check(cjkInitials.contains(where: { $0.display == "雾凇拼音" }), "window CJK initials match failed: \(cjkInitials)")
        let codeID = ContextHotwordStore.shared.matches(
            for: "contexthotword",
            hostBundleID: "com.apple.dt.Xcode",
            limit: 4,
            scene: .code,
            now: baseTime
        )
        try check(codeID.contains(where: { $0.display == "ContextHotwordStore" }), "code identifier prefix match failed: \(codeID)")

        // 宿主隔离：Notes 不应命中 Xcode 的窗口热词
        let crossHost = ContextHotwordStore.shared.matches(
            for: "wusongpinyin",
            hostBundleID: "com.apple.Notes",
            limit: 4,
            scene: .document,
            now: baseTime
        )
        try check(crossHost.isEmpty, "window hotwords leaked across hosts: \(crossHost)")

        // TTL 过期校验（窗口 TTL = 600s）
        let expiredMatches = ContextHotwordStore.shared.matches(
            for: "wusongpinyin",
            hostBundleID: "com.apple.dt.Xcode",
            limit: 4,
            scene: .code,
            now: baseTime.addingTimeInterval(601)
        )
        try check(expiredMatches.isEmpty, "expired window hotwords should not match")

        // 敏感剪贴板类型与 Token 拦截
        try check(ContextHotwordStore.isSensitivePasteboardTypes(["org.nspasteboard.ConcealedType"]),
                  "ConcealedType should be rejected")
        try check(ContextHotwordStore.isSensitivePasteboardTypes(["org.nspasteboard.TransientType"]),
                  "TransientType should be rejected")
        try check(!ContextHotwordStore.isSensitivePasteboardTypes(["public.utf8-plain-text"]),
                  "plain text pasteboard should be allowed")
        try check(ContextHotwordStore.looksLikeSecretOrToken("sk-1234567890abcdef123456"), "API key should be rejected")
        try check(ContextHotwordStore.looksLikeSecretOrToken("ghp_abcdefghijklmnopqrstuvwxyz123456"), "GitHub token should be rejected")

        ContextHotwordStore.shared.ingest(
            text: "sk-secretkeyvalue1234567890",
            source: .clipboard,
            hostBundleID: "com.apple.Notes",
            now: baseTime
        )
        try check(ContextHotwordStore.shared.matches(for: "secretkey", hostBundleID: "com.apple.Notes", limit: 4, scene: .document, now: baseTime).isEmpty,
                  "secret token should not be ingested from clipboard")

        // PrivacyGuard 安全输入态与黑名单拦截热词
        PrivacyGuard.isSecureInputProvider = { true }
        try check(ContextHotwordStore.shared.matches(for: "wusongpinyin", hostBundleID: "com.apple.dt.Xcode", limit: 4, scene: .code, now: baseTime).isEmpty,
                  "secure input should block hotwords")
        PrivacyGuard.isSecureInputProvider = { false }
        ContextHotwordStore.shared.ingest(text: "绝密词条", source: .window, hostBundleID: "com.apple.Terminal", now: baseTime)
        try check(ContextHotwordStore.shared.matches(for: "juemicitiao", hostBundleID: "com.apple.Terminal", limit: 4, scene: .code, now: baseTime).isEmpty,
                  "blacklisted terminal should block hotwords")

        // 开关控制
        UserPrefs.windowHotwordsEnabled = false
        try check(ContextHotwordStore.shared.matches(for: "wusongpinyin", hostBundleID: "com.apple.dt.Xcode", limit: 4, scene: .code, now: baseTime).isEmpty,
                  "windowHotwordsEnabled=false should disable window hotwords")
        UserPrefs.windowHotwordsEnabled = true

        // 9. UpdateChecker: 语义化版本比较
        try check(UpdateChecker.isNewer("0.3.0", than: "0.2.2"), "0.3.0 should be newer than 0.2.2")
        try check(UpdateChecker.isNewer("v0.10.0", than: "0.3.0"), "0.10.0 should be newer than 0.3.0")
        try check(!UpdateChecker.isNewer("v0.3.0", than: "0.3.0"), "v0.3.0 should equal 0.3.0")
        try check(!UpdateChecker.isNewer("0.2.9", than: "0.3.0"), "0.2.9 should not be newer than 0.3.0")

        // 10. CandidateBarMetrics: 超长候选不溢出且短词不意外截断
        let longItem = CandidateItem(index: 0, text: "上沙发沙发上伏安法多发发声法守法的发大水的发案少", isAI: false)
        let shortItem = CandidateItem(index: 1, text: "上", isAI: false)
        try check(
            CandidateBarMetrics.fittingCount([longItem, shortItem], width: CandidatePanelLayout.preferredWidth, fontSize: 16) == 1,
            "23-char candidate should only fit 1 item in compact bar"
        )
        let shortItems = ["可乐", "快乐", "客来", "刻录"].enumerated().map {
            CandidateItem(index: $0.offset, text: $0.element, isAI: false)
        }
        try check(
            CandidateBarMetrics.fittingCount(shortItems, width: CandidatePanelLayout.preferredWidth, fontSize: 16) == 4,
            "4 two-char candidates should all fit in compact bar"
        )
        let threeCharItems = ["谁是谁", "事实上", "是搜索", "事实是", "搜索是"].enumerated().map {
            CandidateItem(index: $0.offset, text: $0.element, isAI: false)
        }
        try check(
            CandidateBarMetrics.fittingCount(threeCharItems, width: CandidatePanelLayout.preferredWidth, fontSize: 16) == 5,
            "5 three-char candidates should all fit in compact bar"
        )
        try check(
            CandidateBarMetrics.availableWidth(for: 396) < 396 - 4 - 30,
            "availableWidth must reserve space for divider and chevron"
        )

        print("PASS privacy guard, personal ranking, iCloud sync, names, schema, per-app, scene router, context hotwords, update checker")
    }
}
