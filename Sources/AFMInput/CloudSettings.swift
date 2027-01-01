import AppKit
import ApplicationServices
import AVFoundation
import IMECore
import RimeKit
import SwiftUI
import UniformTypeIdentifiers

final class CloudSettingsWindowController: NSObject, NSWindowDelegate {
    static let shared = CloudSettingsWindowController()

    private var window: NSWindow?
    private let tabRouter = PrefsTabRouter()

    func show() {
        show(tab: nil)
    }

    func showPersonalization() {
        show(tab: .personalization)
    }

    fileprivate func show(tab: PrefsTab?) {
        if let tab {
            tabRouter.selectedTab = tab
        }
        NSApp.setActivationPolicy(.accessory)
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 640),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false)
        window.title = "Liquid 偏好设置"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(
            rootView: CloudSettingsView(router: tabRouter) { [weak self] in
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

private final class PrefsTabRouter: ObservableObject {
    @Published var selectedTab: PrefsTab = .general
}

private enum PrefsTab: String, CaseIterable, Identifiable {
    case general = "常规"
    case voice = "语音"
    case personalization = "个性化"
    case privacy = "隐私"
    case cloud = "云端 AI"
    case lexicon = "词库与同步"

    var id: String { rawValue }
}

private struct CloudSettingsView: View {
    @ObservedObject var router: PrefsTabRouter
    let onClose: () -> Void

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
    @State private var trendingHotwords = UserPrefs.trendingHotwordsEnabled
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

    // 语音
    @State private var voiceEnabled = UserPrefs.voiceEnabled
    @State private var voiceTrigger = UserPrefs.voiceTriggerMode
    @State private var voiceDefaultMode = UserPrefs.voiceDefaultMode
    @State private var voiceLocale = UserPrefs.voiceLocaleID
    @State private var voiceInputStyle = UserPrefs.voiceInputStyle
    @State private var voiceForceLocal = UserPrefs.voiceForceLocal
    @State private var voiceAdaptiveLearning = UserPrefs.voiceAdaptiveLearning
    @State private var voiceTimeout = UserPrefs.voicePostProcessTimeout
    @State private var voiceWrongInput = ""
    @State private var voiceRightInput = ""
    @State private var voiceCorrections = VoiceProfileStore.shared.corrections
    @State private var voiceStyleSummary = VoiceProfileStore.shared.learnedStyleSummary.joined(separator: "\n")
    @State private var voiceInputMonitoring = VoiceTriggerMonitor.hasInputMonitoringPermission
    @State private var voiceMicOK = AudioCaptureEngine.hasMicrophonePermission
    @State private var voiceAccessibilityOK = AXIsProcessTrusted()
    @State private var voiceLocaleInstalled: Bool? = nil
    @State private var voiceASREngine = UserPrefs.voiceASREngine
    @State private var voicePolishEngine = UserPrefs.voicePolishEngine
    @State private var voiceLocalOpenAIBaseURL = UserPrefs.voiceLocalOpenAIBaseURL
    @State private var voiceLocalOpenAIModel = UserPrefs.voiceLocalOpenAIModel
    @State private var voicePreferBuiltInMic = UserPrefs.voicePreferBuiltInMic
    @State private var qwenHealth: QwenASRLocalClient.HealthStatus = .unreachable
    @State private var qwenInstalling = false
    @State private var voiceHistory: [VoiceHistoryEntry] = VoiceHistoryStore.shared.allEntries
    @State private var voiceStatus = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("", selection: $router.selectedTab) {
                ForEach(PrefsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)

            Group {
                switch router.selectedTab {
                case .general:
                    generalTab
                case .voice:
                    voiceTab
                case .personalization:
                    PersonalizationTabView()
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
        .frame(minWidth: 660, minHeight: 600)
    }

    private var voiceTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Form {
                    Toggle("启用全本地语音输入", isOn: $voiceEnabled)
                        .onChange(of: voiceEnabled) { _, newValue in
                            UserPrefs.voiceEnabled = newValue
                            VoiceTriggerMonitor.shared.refreshConfiguration()
                        }
                    Picker("触发方式", selection: $voiceTrigger) {
                        ForEach(VoiceTriggerMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .onChange(of: voiceTrigger) { _, newValue in
                        UserPrefs.voiceTriggerMode = newValue
                        VoiceTriggerMonitor.shared.refreshConfiguration()
                    }
                    Picker("识别引擎", selection: $voiceASREngine) {
                        ForEach(VoiceASREngine.allCases, id: \.self) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    .onChange(of: voiceASREngine) { _, newValue in
                        UserPrefs.voiceASREngine = newValue
                        if newValue.isQwen {
                            QwenASRLocalClient.shared.ensureRunning(modelID: newValue.rawValue)
                        }
                        refreshVoicePermissions()
                    }
                    Picker("默认处理模式", selection: $voiceDefaultMode) {
                        ForEach(VoiceMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .onChange(of: voiceDefaultMode) { _, newValue in
                        UserPrefs.voiceDefaultMode = newValue
                    }
                    Picker("上屏方式", selection: $voiceInputStyle) {
                        ForEach(VoiceInputStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .onChange(of: voiceInputStyle) { _, newValue in
                        UserPrefs.voiceInputStyle = newValue
                    }
                    Picker("识别语言", selection: $voiceLocale) {
                        Text("自动（中英混说推荐）").tag("auto")
                        Text("简体中文 (zh-CN)").tag("zh-CN")
                        Text("繁體中文 (zh-TW)").tag("zh-TW")
                        Text("English (en-US)").tag("en-US")
                    }
                    .onChange(of: voiceLocale) { _, newValue in
                        UserPrefs.voiceLocaleID = newValue
                    }
                    Picker("润色后端", selection: $voicePolishEngine) {
                        ForEach(VoicePolishEngine.allCases, id: \.self) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    .onChange(of: voicePolishEngine) { _, newValue in
                        UserPrefs.voicePolishEngine = newValue
                        if newValue == .localMLX || newValue == .auto {
                            QwenASRLocalClient.shared.ensureRunning(modelID: UserPrefs.voiceASREngine.rawValue)
                        }
                        refreshVoicePermissions()
                    }
                    if voicePolishEngine == .localOpenAI {
                        TextField("本地端点 URL（如 http://127.0.0.1:11434/v1）", text: $voiceLocalOpenAIBaseURL)
                            .onChange(of: voiceLocalOpenAIBaseURL) { _, newValue in
                                UserPrefs.voiceLocalOpenAIBaseURL = newValue
                            }
                        TextField("模型名（如 qwen3:4b）", text: $voiceLocalOpenAIModel)
                            .onChange(of: voiceLocalOpenAIModel) { _, newValue in
                                UserPrefs.voiceLocalOpenAIModel = newValue
                            }
                    }
                    Toggle("蓝牙耳机连接时优先使用本机麦克风（音质更清、不切通话模式）", isOn: $voicePreferBuiltInMic)
                        .onChange(of: voicePreferBuiltInMic) { _, newValue in
                            UserPrefs.voicePreferBuiltInMic = newValue
                        }
                    Toggle("强制全本地模式（语音绝不发往云端）", isOn: $voiceForceLocal)
                        .onChange(of: voiceForceLocal) { _, newValue in
                            UserPrefs.voiceForceLocal = newValue
                        }
                    Toggle("自适应学习特殊词汇与语气风格", isOn: $voiceAdaptiveLearning)
                        .onChange(of: voiceAdaptiveLearning) { _, newValue in
                            UserPrefs.voiceAdaptiveLearning = newValue
                        }
                    Stepper(
                        String(format: "润色基础超时：%.1f 秒（长句自动加预算，超时回退原文）", voiceTimeout),
                        value: $voiceTimeout,
                        in: 2.0...15.0,
                        step: 0.5
                    )
                    .onChange(of: voiceTimeout) { _, newValue in
                        UserPrefs.voicePostProcessTimeout = newValue
                    }
                }
                .formStyle(.grouped)

                if voiceTrigger.usesF5 {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("提示：F5 自动重映射为独立热键（彻底屏蔽系统听写弹窗），短按切换 Liquid 语音、长按 ≥0.4s 自动唤醒 Siri；关闭或退出 Liquid 时自动恢复原键。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Button("打开系统键盘设置") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .font(.system(size: 11))
                        }
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Text("AFM3：\(VoicePostProcessor.shared.isOnDeviceAvailable ? "✓ 就绪" : "✗ 不可用")")
                        Text("麦克风：\(voiceMicOK ? "✓ 已授权" : "○ 未授权")")
                        Text("语音模型(\(voiceLocale))：\(voiceLocaleInstalled == true ? "✓ 已就绪" : (voiceLocaleInstalled == false ? "○ 待下载" : "检查中…"))")
                    }
                    .font(.system(size: 11))

                    HStack(spacing: 12) {
                        Text("输入监控(F5)：\(voiceInputMonitoring ? "✓ 已授权" : "○ 未授权")")
                        Text("辅助功能：\(voiceAccessibilityOK ? "✓ 已授权" : "○ 未授权")")
                        Text("Qwen3-ASR：\(qwenStatusText)")
                        Text("MLX 润色：\(mlxPolishStatusText)")
                        Spacer()
                    }
                    .font(.system(size: 11))

                    HStack(spacing: 8) {
                        if voiceASREngine.isQwen && !qwenHealth.ready {
                            Button(qwenInstalling ? "正在安装…" : (QwenASRLocalClient.shared.isInstalled ? "启动 Qwen3-ASR" : "安装 Qwen3-ASR")) {
                                if QwenASRLocalClient.shared.isInstalled {
                                    QwenASRLocalClient.shared.ensureRunning(modelID: voiceASREngine.rawValue)
                                    voiceStatus = "正在后台启动并加载 \(voiceASREngine.shortName)…"
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                                        refreshVoicePermissions()
                                    }
                                } else {
                                    qwenInstalling = true
                                    voiceStatus = "正在安装本地 MLX 环境并下载 \(voiceASREngine.shortName)…"
                                    QwenASRLocalClient.shared.installInBackground(modelID: voiceASREngine.rawValue) { ok, msg in
                                        qwenInstalling = false
                                        voiceStatus = msg
                                        refreshVoicePermissions()
                                    }
                                }
                            }
                            .disabled(qwenInstalling)
                            .font(.system(size: 11))
                        }
                        if !voiceMicOK {
                            Button("授权麦克风") {
                                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                                    Task {
                                        _ = await AudioCaptureEngine.ensureMicrophonePermission()
                                        refreshVoicePermissions()
                                    }
                                } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .font(.system(size: 11))
                        }
                        if !voiceInputMonitoring {
                            Button("授权输入监控") {
                                _ = VoiceTriggerMonitor.requestInputMonitoringPermission()
                                refreshVoicePermissions()
                            }
                            .font(.system(size: 11))
                        }
                        Button("打开授权引导向导…") {
                            PermissionOnboardingWindowController.shared.show()
                        }
                        .font(.system(size: 11))
                        Button("刷新状态") {
                            refreshVoicePermissions()
                        }
                        .font(.system(size: 11))
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                Divider()
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("专有词汇、纠错映射、分场景/按应用语气与学习样本")
                            .font(.system(size: 12, weight: .semibold))
                        Text("已融合拼音高频词、gbrain/通讯录人名与语音改写样本，可在「个性化」页集中管理。")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("前往「个性化」→") {
                        router.selectedTab = .personalization
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                Divider()
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("最近语音记录（本地防丢，共 \(voiceHistory.count) 条）")
                            .font(.system(size: 12, weight: .semibold))
                        if let latest = voiceHistory.first {
                            Text(latest.finalText)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        } else {
                            Text("暂无语音记录。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if voiceHistory.first != nil {
                        Button("重贴上次") {
                            VoiceSessionController.shared.repasteLastResult()
                        }
                        .controlSize(.small)
                        Button("复制") {
                            if let latest = voiceHistory.first {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(latest.finalText, forType: .string)
                                voiceStatus = "已复制最近语音结果。"
                            }
                        }
                        .controlSize(.small)
                        Button("清空") {
                            VoiceHistoryStore.shared.clear()
                            voiceHistory = []
                            voiceStatus = "已清空本地语音记录。"
                        }
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                if !voiceStatus.isEmpty {
                    Text(voiceStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { refreshVoicePermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshVoicePermissions()
        }
    }

    private var qwenStatusText: String {
        if qwenInstalling { return "安装中…" }
        if !QwenASRLocalClient.shared.isInstalled { return "○ 未安装" }
        if qwenHealth.ready { return "✓ 就绪" }
        if qwenHealth.loading { return "加载模型中…" }
        if qwenHealth.reachable, let err = qwenHealth.error, !err.isEmpty { return "✗ 异常" }
        return "○ 待启动"
    }

    private var mlxPolishStatusText: String {
        if !qwenHealth.reachable { return "○ 待启动" }
        if !qwenHealth.polishInstalled { return "○ 未装 mlx-lm" }
        if qwenHealth.polishReady { return "✓ 就绪" }
        if qwenHealth.polishLoading { return "加载中…" }
        if let err = qwenHealth.polishError, !err.isEmpty { return "✗ 异常" }
        return "○ 未加载"
    }

    private func refreshVoicePermissions() {
        voiceMicOK = AudioCaptureEngine.hasMicrophonePermission
        voiceInputMonitoring = VoiceTriggerMonitor.hasInputMonitoringPermission
        voiceAccessibilityOK = AXIsProcessTrusted()
        voiceHistory = VoiceHistoryStore.shared.allEntries
        if voiceInputMonitoring {
            VoiceTriggerMonitor.shared.refreshConfiguration()
        }
        let locale = (voiceLocale == "auto") ? "zh-CN" : voiceLocale
        Task {
            let installed = await AppleSpeechAnalyzerBackend.isLocaleInstalled(locale)
            let health = await QwenASRLocalClient.shared.fetchHealth()
            await MainActor.run {
                if voiceLocale == locale {
                    voiceLocaleInstalled = installed
                }
                qwenHealth = health
            }
        }
    }

    private func exportVoiceProfile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "liquid-voice-profile.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try VoiceProfileStore.shared.exportJSONData()
            try data.write(to: url, options: .atomic)
            voiceStatus = "已导出到 \(url.lastPathComponent)。"
        } catch {
            voiceStatus = "导出失败：\(error.localizedDescription)"
        }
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
                Toggle("联网热词（仅单向拉取公开热榜，不上传输入）", isOn: $trendingHotwords)
                    .onChange(of: trendingHotwords) { _, newValue in
                        UserPrefs.trendingHotwordsEnabled = newValue
                        if newValue { TrendingHotwordsStore.shared.refreshIfNeeded() }
                    }
            }
            .formStyle(.grouped)
            .frame(maxHeight: 145)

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
        .onAppear {
            windowHotwords = UserPrefs.windowHotwordsEnabled
            clipboardHotwords = UserPrefs.clipboardHotwordsEnabled
            trendingHotwords = UserPrefs.trendingHotwordsEnabled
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

            // 兜底闸门拦下的同步只写 error 日志,这里把原因亮出来,避免"怎么没同步"变成哑谜
            if case .blocked(let reason)? = GbrianSync.shared.lastOutcome, syncBackend == "gbrain" {
                Label("gbrain 同步已拦截：\(reason)", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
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
