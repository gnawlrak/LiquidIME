import AppKit
import IMECore
import RimeKit
import SwiftUI
import UniformTypeIdentifiers

final class CloudSettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = CloudSettingsWindowController()

    private var window: NSWindow?

    func show() {
        NSApp.setActivationPolicy(.accessory)
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Liquid 偏好设置"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: CloudSettingsView { [weak self] in
                self?.window?.orderOut(nil)
            })
        window.center()
        window.setFrameAutosaveName("LiquidCloudSettings")
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window?.orderOut(nil)
    }
}

private enum PrefsTab: String, CaseIterable, Identifiable {
    case general = "常规"
    case privacy = "隐私"
    case cloud = "云端 AI"
    case lexicon = "词库与同步"

    var id: String { rawValue }
}

private struct CloudSettingsView: View {
    let onClose: () -> Void

    @State private var selectedTab: PrefsTab = .general

    // 常规
    @State private var schemas: [RimeSchemaInfo] = RimeEngine.shared.availableSchemas()
    @State private var selectedSchema = RimeEngine.preferredSchema
    @State private var fontSize = UserPrefs.candidateFontSize
    @State private var fullWidthPunct = UserPrefs.fullWidthPunct
    @State private var fuzzyPinyin = UserPrefs.fuzzyPinyin
    @State private var fuzzyPairs = UserPrefs.fuzzyPairs
    @State private var simplification = UserPrefs.simplification
    @State private var fmEnhance = UserPrefs.fmEnhance
    @State private var sceneRouting = UserPrefs.sceneRoutingEnabled
    @State private var generalStatus = ""

    // 隐私
    @State private var windowHotwords = UserPrefs.windowHotwordsEnabled
    @State private var clipboardHotwords = UserPrefs.clipboardHotwordsEnabled
    @State private var customBlacklist = PrivacyGuard.customBlockedBundleIDs
    @State private var newBundleID = ""
    @State private var privacyStatus = ""

    // 云端 AI & 人名
    @State private var enabled = ModelPrefs.cloudEnabled
    @State private var format = ModelPrefs.cloudFormat
    @State private var baseURL = ModelPrefs.cloudBaseURL
    @State private var model = ModelPrefs.cloudModel
    @State private var apiKey = ModelPrefs.cloudAPIKey
    @State private var excludeEnglishNames = UserPrefs.excludeEnglishNames
    @State private var status = ""
    @State private var testing = false

    // 词库与同步
    @State private var entryCount = PersonalRanking.shared.entryCount
    @State private var syncBackend = HabitSyncManager.shared.activeBackendID
    @State private var contactsAuthorized = NameSourceStore.shared.contactsAuthorized
    @State private var nameCount = NameSourceStore.shared.nameCount
    @State private var lexiconStatus = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $selectedTab) {
                ForEach(PrefsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            Group {
                switch selectedTab {
                case .general:
                    generalTab
                case .privacy:
                    privacyTab
                case .cloud:
                    cloudTab
                case .lexicon:
                    lexiconTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            HStack {
                Spacer()
                Button("关闭", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 560, minHeight: 520)
    }

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                if !schemas.isEmpty {
                    Picker("输入方案", selection: $selectedSchema) {
                        ForEach(schemas, id: \.id) { schema in
                            Text("\(schema.name) (\(schema.id))").tag(schema.id)
                        }
                    }
                    .onChange(of: selectedSchema) { _, newValue in
                        RimeEngine.preferredSchema = newValue
                        generalStatus = "已保存默认方案 \(newValue)（新会话或切换后生效）。"
                    }
                }
                Stepper("候选字号：\(fontSize) pt", value: $fontSize, in: 13...22)
                    .onChange(of: fontSize) { _, newValue in
                        UserPrefs.candidateFontSize = newValue
                    }
                Toggle("中文全角标点", isOn: $fullWidthPunct)
                    .onChange(of: fullWidthPunct) { _, newValue in
                        UserPrefs.fullWidthPunct = newValue
                    }
                Toggle("模糊音（平翘舌 / n-l / 前后鼻音）", isOn: $fuzzyPinyin)
                    .onChange(of: fuzzyPinyin) { _, newValue in
                        UserPrefs.fuzzyPinyin = newValue
                        generalStatus = "正在更新模糊音配置并重新部署 Rime…"
                        DispatchQueue.global(qos: .userInitiated).async {
                            let ok = RimeEngine.shared.setFuzzyPinyinEnabled(
                                newValue, pairs: Array(UserPrefs.fuzzyPairs))
                            DispatchQueue.main.async {
                                generalStatus = ok ? "模糊音已\(newValue ? "开启" : "关闭")。" : "模糊音配置写入失败。"
                            }
                        }
                    }
                if fuzzyPinyin {
                    ForEach(RimeEngine.fuzzyPairCatalog, id: \.id) { pair in
                        Toggle("　　\(pair.label)", isOn: Binding(
                            get: { fuzzyPairs.contains(pair.id) },
                            set: { on in
                                var updated = fuzzyPairs
                                if on { updated.insert(pair.id) } else { updated.remove(pair.id) }
                                fuzzyPairs = updated
                                UserPrefs.fuzzyPairs = updated
                                generalStatus = "正在更新模糊音配置并重新部署 Rime…"
                                DispatchQueue.global(qos: .userInitiated).async {
                                    let ok = RimeEngine.shared.setFuzzyPinyinEnabled(true, pairs: Array(updated))
                                    DispatchQueue.main.async {
                                        generalStatus = ok ? "模糊音对已更新。" : "模糊音配置写入失败。"
                                    }
                                }
                            }))
                    }
                }
                Toggle("繁體输出 (traditionalization)", isOn: $simplification)
                    .onChange(of: simplification) { _, newValue in
                        UserPrefs.simplification = newValue
                    }
                Toggle("AI 候选与整句增强", isOn: $fmEnhance)
                    .onChange(of: fmEnhance) { _, newValue in
                        UserPrefs.fmEnhance = newValue
                    }
                Toggle("场景化路由（按编程/聊天/文档自动调节）", isOn: $sceneRouting)
                    .onChange(of: sceneRouting) { _, newValue in
                        UserPrefs.sceneRoutingEnabled = newValue
                    }
            }
            .formStyle(.grouped)

            HStack(spacing: 10) {
                Button("重新部署 Rime") {
                    generalStatus = "正在重新部署 Rime…"
                    DispatchQueue.global(qos: .userInitiated).async {
                        let ok = RimeEngine.shared.redeploy()
                        let list = RimeEngine.shared.availableSchemas()
                        DispatchQueue.main.async {
                            schemas = list
                            generalStatus = ok ? "Rime 重新部署完成。" : "Rime 重新部署未完成（引擎未就绪）。"
                        }
                    }
                }
                Button("依赖自检…") {
                    DependencyChecker.showAlert()
                }
                Button("检查更新…") {
                    UpdateChecker.checkInteractive()
                }
                Button("清除按应用记忆") {
                    UserPrefs.clearPerAppAsciiOverrides()
                    generalStatus = "已清除各应用的中英文覆盖记忆。"
                }
            }

            if !generalStatus.isEmpty {
                Text(generalStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var privacyTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("安全输入态（密码框等）会自动屏蔽上下文采集、AI 请求与个人词频记录。以下应用默认或自定义屏蔽上下文采集与云端/端侧 AI：")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Toggle("窗口上下文热词（仅内存，受黑名单保护）", isOn: $windowHotwords)
                    .onChange(of: windowHotwords) { _, newValue in
                        UserPrefs.windowHotwordsEnabled = newValue
                    }
                Toggle("剪贴板热词（自动跳过密码与敏感类型）", isOn: $clipboardHotwords)
                    .onChange(of: clipboardHotwords) { _, newValue in
                        UserPrefs.clipboardHotwordsEnabled = newValue
                    }
            }
            .formStyle(.grouped)
            .frame(maxHeight: 110)

            HStack(spacing: 8) {
                TextField("添加 Bundle ID（如 com.example.app）", text: $newBundleID)
                Button("添加") {
                    let trimmed = newBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    customBlacklist.append(trimmed)
                    PrivacyGuard.customBlockedBundleIDs = customBlacklist
                    customBlacklist = PrivacyGuard.customBlockedBundleIDs
                    newBundleID = ""
                    privacyStatus = "已添加 \(trimmed) 到敏感应用黑名单。"
                }
                .disabled(newBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            List {
                Section("自定义黑名单") {
                    if customBlacklist.isEmpty {
                        Text("暂无自定义黑名单条目")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(customBlacklist, id: \.self) { item in
                            HStack {
                                Text(item)
                                Spacer()
                                Button("移除") {
                                    customBlacklist.removeAll { $0 == item }
                                    PrivacyGuard.customBlockedBundleIDs = customBlacklist
                                    privacyStatus = "已移除 \(item)。"
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                Section("内置默认黑名单（终端与密码管理器）") {
                    ForEach(PrivacyGuard.defaultBlockedBundleIDs.sorted(), id: \.self) { item in
                        Text(item)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Button("恢复默认黑名单") {
                    PrivacyGuard.resetCustomBlacklist()
                    customBlacklist = []
                    privacyStatus = "已清空自定义黑名单，保留内置安全屏蔽。"
                }
                Button("清空上下文热词缓存") {
                    ContextHotwordStore.shared.clear()
                    privacyStatus = "已清空内存中的窗口/剪贴板热词。"
                }
                Spacer()
                Text(privacyStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var cloudTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("云端 LLM")
                    .font(.headline)
                Spacer()
                Toggle("启用", isOn: $enabled)
                    .toggleStyle(.switch)
            }

            Text("云端启用后，AI 候选优先走云端：会发送当前拼音、候选和光标前少量上文。2-6 字母简拼失败直接回 Rime，长句 AFM 失败回落端侧。API Key 存 macOS Keychain。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Form {
                Picker("接口格式", selection: $format) {
                    Text("OpenAI 兼容").tag("openai")
                    Text("Anthropic Messages").tag("anthropic")
                }
                TextField("接口地址", text: $baseURL, prompt: Text("https://api.deepseek.com/v1"))
                TextField("模型名", text: $model, prompt: Text("deepseek-chat"))
                SecureField("API Key", text: $apiKey, prompt: Text("sk-..."))
            }
            .formStyle(.grouped)

            HStack(spacing: 10) {
                Menu("填入预设") {
                    Button("DeepSeek") {
                        format = "openai"
                        baseURL = "https://api.deepseek.com/v1"
                        model = "deepseek-chat"
                    }
                    Button("OpenAI") {
                        format = "openai"
                        baseURL = "https://api.openai.com/v1"
                        model = "gpt-4.1-mini"
                    }
                    Button("Anthropic") {
                        format = "anthropic"
                        baseURL = "https://api.anthropic.com"
                        model = "claude-sonnet-4-5"
                    }
                    Button("Ollama（本机）") {
                        format = "openai"
                        baseURL = "http://127.0.0.1:11434/v1"
                        model = "qwen3:8b"
                    }
                }
                .menuStyle(.borderlessButton)
                .frame(width: 110)

                Button(testing ? "测试中…" : "测试连接") {
                    testConnection()
                }
                .disabled(testing || baseURL.isEmpty || model.isEmpty)

                Spacer()

                Button("保存配置") {
                    save()
                }
            }

            Divider()
            Toggle("人名候选排除纯英文名 (如 Tom)", isOn: $excludeEnglishNames)
                .onChange(of: excludeEnglishNames) { _, excluded in
                    UserPrefs.excludeEnglishNames = excluded
                    status = excluded ? "已排除纯英文名。" : "已恢复英文名。"
                }

            Text(status)
                .font(.system(size: 11))
                .foregroundStyle(status.hasPrefix("✗") ? Color.red : Color.secondary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var lexiconTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                HStack {
                    Text("个人词频记录")
                    Spacer()
                    Text("\(entryCount) 条")
                        .foregroundStyle(.secondary)
                }

                Picker("同步后端", selection: $syncBackend) {
                    Text("关闭").tag("none")
                    Text("iCloud Drive").tag("icloud")
                    if GbrianSync.isEnabled {
                        Text("gbrain").tag("gbrain")
                    }
                }
                .onChange(of: syncBackend) { _, newValue in
                    UserPrefs.syncBackendID = newValue
                    HabitSyncManager.shared.start()
                    lexiconStatus = "同步后端已切换为 \(newValue)。"
                }

                HStack {
                    Text("人名库 (\(nameCount) 条)")
                    Spacer()
                    Text(contactsAuthorized ? "通讯录已授权" : "通讯录未授权")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack(spacing: 10) {
                Button("导出词频 JSON…") {
                    exportRanking()
                }
                Button("导入词频 JSON…") {
                    importRanking()
                }
                Button("清空个人词频") {
                    clearRanking()
                }
                Button("立即同步") {
                    HabitSyncManager.shared.syncNow { msg in
                        entryCount = PersonalRanking.shared.entryCount
                        lexiconStatus = msg
                    }
                }
            }

            HStack(spacing: 10) {
                Button("打开自定义人名词表") {
                    let url = NameSourceStore.shared.ensureCustomNamesFileExists()
                    NSWorkspace.shared.open(url)
                    lexiconStatus = "已打开 \(url.lastPathComponent)"
                }
                Button("刷新人名库") {
                    NameSourceStore.shared.reload { count in
                        nameCount = count
                        lexiconStatus = "已刷新人名库，共 \(count) 条。"
                    }
                }
                if !contactsAuthorized {
                    Button("授权系统通讯录") {
                        NameSourceStore.shared.requestContactsAccess { granted in
                            contactsAuthorized = granted
                            nameCount = NameSourceStore.shared.nameCount
                            lexiconStatus = granted ? "通讯录已授权并加载。" : "通讯录未授权。"
                        }
                    }
                }
            }

            if !lexiconStatus.isEmpty {
                Text(lexiconStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func save() {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: ModelPrefs.cloudEnabledKey)
        defaults.set(format == "anthropic" ? "anthropic" : "openai",
                     forKey: ModelPrefs.cloudFormatKey)
        defaults.set(baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: ModelPrefs.cloudBaseURLKey)
        defaults.set(model.trimmingCharacters(in: .whitespacesAndNewlines),
                     forKey: ModelPrefs.cloudModelKey)
        defaults.set(format, forKey: ModelPrefs.cloudProviderKey)
        CloudKeychain.store(apiKey)
        defaults.removeObject(forKey: ModelPrefs.cloudAPIKeyKey)
        status = "已保存。下一次 AI 请求生效。"
    }

    private func testConnection() {
        testing = true
        status = "正在请求…"
        let base = baseURL
        let key = apiKey
        let modelName = model
        let wire = format
        Task {
            let result = await CloudProviderModel.probe(
                baseURL: base, apiKey: key, modelName: modelName, wireFormat: wire)
            await MainActor.run {
                testing = false
                status = result
            }
        }
    }

    private func exportRanking() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "liquid-personal-ranking.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try PersonalRanking.shared.exportJSONData()
            try data.write(to: url, options: .atomic)
            lexiconStatus = "已导出到 \(url.lastPathComponent)。"
        } catch {
            lexiconStatus = "导出失败：\(error.localizedDescription)"
        }
    }

    private func importRanking() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let count = try PersonalRanking.shared.importJSONData(data, merge: true)
            entryCount = PersonalRanking.shared.entryCount
            lexiconStatus = "已合并导入，当前共 \(count) 条词频记录。"
        } catch {
            lexiconStatus = "导入失败：\(error.localizedDescription)"
        }
    }

    private func clearRanking() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认清空全部个人学习词频？"
        alert.informativeText = "此操作会清除本地积累的选词频率与短语记忆，且不可撤销。"
        alert.addButton(withTitle: "清空")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        PersonalRanking.shared.clearAll()
        entryCount = PersonalRanking.shared.entryCount
        lexiconStatus = "已清空个人词频。"
    }
}
