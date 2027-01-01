import AppKit
import IMECore
import SwiftUI
import UniformTypeIdentifiers

struct PersonalizationTabView: View {
    var scrollable: Bool = true

    @State private var glossary: [String]
    @State private var corrections: [String: String]
    @State private var pendingPromotions: [VoiceProfileStore.PromotionCandidate]
    @State private var examples: [VoiceEditExample]
    @State private var styleSummary: String
    @State private var appOverrides: [String: VoiceStyleRules]
    @State private var selectedScene: InputScene = .chat
    @State private var editingRules: VoiceStyleRules
    @State private var newGlossaryTerm = ""
    @State private var newWrong = ""
    @State private var newRight = ""
    @State private var newAppBundleID = ""
    @State private var isSummarizing = false
    @State private var statusMessage = ""
    @State private var typingTermCount: Int
    @State private var nameCount: Int
    @State private var trendingEnabled: Bool
    @State private var trendingItems: [TrendingHotwordItem]
    @State private var trendingUpdatedAt: Date?
    @State private var trendingSourceCounts: [String: Int]
    @State private var isRefreshingTrending = false

    private let quickApps: [(label: String, bundleID: String)] = [
        ("微信", "com.tencent.xinwechat"),
        ("Antigravity", "com.google.antigravity"),
        ("Xcode", "com.apple.dt.xcode"),
        ("邮件", "com.apple.mail"),
        ("备忘录", "com.apple.notes"),
    ]

    init(
        scrollable: Bool = true,
        glossary: [String] = VoiceProfileStore.shared.glossary,
        corrections: [String: String] = VoiceProfileStore.shared.corrections,
        pendingPromotions: [VoiceProfileStore.PromotionCandidate] = VoiceProfileStore.shared.pendingPromotions,
        examples: [VoiceEditExample] = VoiceProfileStore.shared.recentExamples(limit: 20).reversed(),
        styleSummary: String = VoiceProfileStore.shared.learnedStyleSummary.joined(separator: "\n"),
        appOverrides: [String: VoiceStyleRules] = VoiceProfileStore.shared.appStyleOverrides,
        editingRules: VoiceStyleRules = VoiceProfileStore.shared.styleRules(for: .chat),
        typingTermCount: Int = PersonalRanking.shared.personalTermCount,
        nameCount: Int = NameSourceStore.shared.nameCount,
        trendingEnabled: Bool = UserPrefs.trendingHotwordsEnabled,
        trendingItems: [TrendingHotwordItem] = TrendingHotwordsStore.shared.snapshot().items,
        trendingUpdatedAt: Date? = TrendingHotwordsStore.shared.snapshot().updatedAt,
        trendingSourceCounts: [String: Int] = TrendingHotwordsStore.shared.snapshot().sourceCounts,
        statusMessage: String = ""
    ) {
        self.scrollable = scrollable
        _glossary = State(initialValue: glossary)
        _corrections = State(initialValue: corrections)
        _pendingPromotions = State(initialValue: pendingPromotions)
        _examples = State(initialValue: examples)
        _styleSummary = State(initialValue: styleSummary)
        _appOverrides = State(initialValue: appOverrides)
        _editingRules = State(initialValue: editingRules)
        _typingTermCount = State(initialValue: typingTermCount)
        _nameCount = State(initialValue: nameCount)
        _trendingEnabled = State(initialValue: trendingEnabled)
        _trendingItems = State(initialValue: trendingItems)
        _trendingUpdatedAt = State(initialValue: trendingUpdatedAt)
        _trendingSourceCounts = State(initialValue: trendingSourceCounts)
        _statusMessage = State(initialValue: statusMessage)
    }

    var body: some View {
        Group {
            if scrollable {
                ScrollView {
                    contentStack
                        .padding(14)
                }
            } else {
                contentStack
                    .padding(14)
            }
        }
        .onAppear {
            if scrollable { reloadFromStore() }
        }
        .onReceive(NotificationCenter.default.publisher(for: TrendingHotwordsStore.didUpdateNotification)) { _ in
            if scrollable { reloadTrendingState() }
        }
    }

    private var contentStack: some View {
        VStack(alignment: .leading, spacing: 12) {
            overviewCard
            trendingHotwordsCard
            vocabularyCard
            correctionsCard
            sceneAndAppStyleCard
            styleSummaryCard
            examplesAndIO
            if !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 1. 词库融合总览

    private var overviewCard: some View {
        sectionCard(title: "词库融合总览", icon: "sparkles") {
            HStack(spacing: 8) {
                statPill(label: "语音专有词", value: "\(glossary.count)", color: .blue)
                statPill(label: "纠错词条", value: "\(corrections.count)", color: .green)
                statPill(label: "拼音高频词", value: "\(typingTermCount)", color: .orange)
                statPill(label: "人名/gbrain", value: "\(nameCount)", color: .purple)
                statPill(label: "联网热词", value: "\(trendingItems.count)", color: .teal)
            }
            Text("以上词库在语音识别时自动融合注入，并对同音专有名词进行精准纠偏（严格受隐私守卫保护）。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 1.5 联网热词

    private var trendingHotwordsCard: some View {
        sectionCard(title: "联网热词（普通打字 + 语音同步生效）", icon: "flame") {
            HStack(spacing: 10) {
                Toggle("启用联网热词（每 \(UserPrefs.trendingHotwordsRefreshHours) 小时后台静默更新）", isOn: $trendingEnabled)
                    .font(.system(size: 11.5))
                    .onChange(of: trendingEnabled) { _, newValue in
                        UserPrefs.trendingHotwordsEnabled = newValue
                        if newValue {
                            isRefreshingTrending = true
                            TrendingHotwordsStore.shared.refreshIfNeeded(force: false) { snap in
                                applyTrendingSnapshot(snap)
                            }
                        }
                    }
                Spacer()
                Button(isRefreshingTrending ? "更新中…" : "立即更新热词") {
                    isRefreshingTrending = true
                    TrendingHotwordsStore.shared.refreshIfNeeded(force: true) { snap in
                        applyTrendingSnapshot(snap)
                        if let err = snap.lastError {
                            statusMessage = "联网热词更新未完成：\(err)"
                        } else {
                            statusMessage = "已更新 \(snap.items.count) 个联网热词（\(snap.sourceCounts.count) 个公开来源）。"
                        }
                    }
                }
                .controlSize(.small)
                .disabled(isRefreshingTrending)
                Button("清空缓存") {
                    TrendingHotwordsStore.shared.clearCache()
                    reloadTrendingState()
                    statusMessage = "已清空联网热词缓存（保留基础词）。"
                }
                .controlSize(.small)
            }

            Text("仅单向拉取国内（百度/B站/抖音/头条/IT之家/V2EX）与海外（维基百科中英热榜/Google Trends/Google News 国际·体育·科技/BBC中文/Hacker News/HuggingFace）公开热榜，绝不上传任何用户输入；点击下方热词可固定到专有词汇表。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Text("当前词数：\(trendingItems.count)")
                Text("来源：\(trendingSourceCounts.count)")
                if let trendingUpdatedAt {
                    Text("上次更新：\(trendingUpdatedAt.formatted(date: .abbreviated, time: .shortened))")
                } else {
                    Text("上次更新：内置基础词")
                }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)

            if !trendingItems.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(trendingItems.prefix(14), id: \.term) { item in
                        Button {
                            VoiceProfileStore.shared.addGlossaryTerm(item.term)
                            reloadFromStore()
                            statusMessage = "已固定「\(item.term)」到专有词汇表。"
                        } label: {
                            HStack(spacing: 3) {
                                Text(item.term)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                                Image(systemName: "pin")
                                    .font(.system(size: 8.5))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.teal.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: - 2. 专有词汇表

    private var vocabularyCard: some View {
        sectionCard(title: "专有词汇表（Glossary）", icon: "text.book.closed") {
            HStack(spacing: 8) {
                TextField("添加专有词 / 产品名 / 术语（如 LiquidIME、Rime）", text: $newGlossaryTerm)
                    .font(.system(size: 12))
                Button("添加") {
                    VoiceProfileStore.shared.addGlossaryTerm(newGlossaryTerm)
                    newGlossaryTerm = ""
                    reloadFromStore()
                    statusMessage = "已添加专有词。"
                }
                .disabled(newGlossaryTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if glossary.isEmpty {
                Text("暂无手动添加的专有词。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(glossary, id: \.self) { term in
                        HStack(spacing: 4) {
                            Text(term)
                                .font(.system(size: 11))
                                .lineLimit(1)
                            Button {
                                VoiceProfileStore.shared.removeGlossaryTerm(term)
                                reloadFromStore()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    }
                }
            }
        }
    }

    // MARK: - 3. 纠错映射 & 待晋升候选

    private var correctionsCard: some View {
        sectionCard(title: "误听纠错与自动晋升", icon: "arrow.left.arrow.right") {
            HStack(spacing: 8) {
                TextField("误听词（如 瑞姆）", text: $newWrong)
                    .font(.system(size: 12))
                Text("→")
                    .foregroundStyle(.secondary)
                TextField("正写词（如 Rime）", text: $newRight)
                    .font(.system(size: 12))
                Button("添加") {
                    VoiceProfileStore.shared.setCorrection(wrong: newWrong, right: newRight)
                    newWrong = ""
                    newRight = ""
                    reloadFromStore()
                    statusMessage = "已添加纠错映射。"
                }
                .disabled(newWrong.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || newRight.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !corrections.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(corrections.keys.sorted(), id: \.self) { wrong in
                        HStack {
                            Text("\(wrong) → \(corrections[wrong] ?? "")")
                                .font(.system(size: 11.5))
                            Spacer()
                            Button("删除") {
                                VoiceProfileStore.shared.removeCorrection(wrong: wrong)
                                reloadFromStore()
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 11))
                        }
                    }
                }
            }

            if !pendingPromotions.isEmpty {
                Divider()
                Text("待晋升候选（改过 1 次，再次修改自动转正）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                ForEach(pendingPromotions.prefix(6)) { item in
                    HStack {
                        Text("\(item.wrong) → \(item.right)")
                            .font(.system(size: 11.5))
                        Text("(\(item.count)/2)")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("立即记住") {
                            VoiceProfileStore.shared.promoteCandidate(wrong: item.wrong, right: item.right)
                            reloadFromStore()
                            statusMessage = "已晋升：\(item.wrong) → \(item.right)"
                        }
                        .controlSize(.mini)
                    }
                }
            }
        }
    }

    // MARK: - 4. 分场景 & 按应用语气排版规则

    private var sceneAndAppStyleCard: some View {
        sectionCard(title: "分场景与按应用语气规则", icon: "slider.horizontal.3") {
            Picker("场景", selection: $selectedScene) {
                ForEach(InputScene.allCases, id: \.self) { scene in
                    Text(scene.displayName).tag(scene)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedScene) { _, newScene in
                editingRules = VoiceProfileStore.shared.styleRules(for: newScene)
            }

            HStack(spacing: 6) {
                Text("一键预设：")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                ForEach(VoiceStylePreset.allCases, id: \.self) { preset in
                    Button(preset.displayName) {
                        editingRules = preset.rules
                        VoiceProfileStore.shared.setStyleRules(editingRules, for: selectedScene)
                        statusMessage = "已将「\(selectedScene.displayName)」设为「\(preset.displayName)」。"
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 14) {
                Picker("语气", selection: $editingRules.tone) {
                    ForEach(VoiceToneLevel.allCases, id: \.self) { tone in
                        Text(tone.displayName).tag(tone)
                    }
                }
                .frame(width: 150)
                Toggle("去句末句号", isOn: $editingRules.stripTrailingPeriod)
                Toggle("中英空格", isOn: $editingRules.cjkLatinSpacing)
                Toggle("分点列表", isOn: $editingRules.autoListFormatting)
            }
            .font(.system(size: 11.5))
            .onChange(of: editingRules) { _, newValue in
                VoiceProfileStore.shared.setStyleRules(newValue, for: selectedScene)
            }

            HStack(spacing: 8) {
                Text("附加偏好")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("例如：少用书面套话，保留代码英文原词（≤60字）", text: $editingRules.customInstruction)
                    .font(.system(size: 11.5))
            }

            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text("按应用单独覆盖（将当前规则绑定到指定 Bundle ID）")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    TextField("如 com.tencent.xinwechat", text: $newAppBundleID)
                        .font(.system(size: 11.5))
                    Button("绑定当前规则") {
                        let id = newAppBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !id.isEmpty else { return }
                        VoiceProfileStore.shared.setAppStyleRules(editingRules, for: id)
                        newAppBundleID = ""
                        reloadFromStore()
                        statusMessage = "已为 \(id) 绑定独立语气规则。"
                    }
                    .controlSize(.small)
                    .disabled(newAppBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack(spacing: 6) {
                    ForEach(quickApps, id: \.bundleID) { app in
                        Button("+ \(app.label)") {
                            newAppBundleID = app.bundleID
                        }
                        .controlSize(.mini)
                    }
                }
                if !appOverrides.isEmpty {
                    ForEach(appOverrides.keys.sorted(), id: \.self) { id in
                        if let rules = appOverrides[id] {
                            HStack {
                                Text("\(id) · \(rules.tone.displayName)\(rules.stripTrailingPeriod ? " · 去句号" : "")")
                                    .font(.system(size: 11))
                                Spacer()
                                Button("移除") {
                                    VoiceProfileStore.shared.removeAppStyleRules(for: id)
                                    reloadFromStore()
                                }
                                .buttonStyle(.borderless)
                                .font(.system(size: 11))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 5. 个人表达画像摘要

    private var styleSummaryCard: some View {
        sectionCard(title: "个人表达画像摘要（Layer 3）", icon: "person.text.rectangle") {
            TextEditor(text: $styleSummary)
                .font(.system(size: 11.5))
                .frame(height: 58)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
            HStack(spacing: 8) {
                Button("保存风格摘要") {
                    let lines = styleSummary.split(whereSeparator: \.isNewline).map(String.init)
                    VoiceProfileStore.shared.updateStyleSummary(lines)
                    reloadFromStore()
                    statusMessage = "已保存个人表达画像。"
                }
                .controlSize(.small)
                Button(isSummarizing ? "正在提炼…" : "立即提炼画像") {
                    isSummarizing = true
                    VoiceLearningObserver.shared.refreshStyleSummaryNow { summary in
                        isSummarizing = false
                        reloadFromStore()
                        statusMessage = summary.isEmpty
                            ? "样本较少或 AFM3 暂不可用，请先多使用几次语音改写。"
                            : "已提炼 \(summary.count) 条个人表达偏好。"
                    }
                }
                .controlSize(.small)
                .disabled(isSummarizing || examples.isEmpty)
            }
        }
    }

    // MARK: - 6. 已学改写样本 & 导入导出

    private var examplesAndIO: some View {
        sectionCard(title: "已学改写样本（Layer 2 · 最近 \(examples.count) 条）", icon: "clock.arrow.circlepath") {
            if examples.isEmpty {
                Text("尚无学习样本。语音上屏后 5 秒内按 ⌥Z 还原，或直接改字微调，系统会自动记录。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(examples.prefix(8).enumerated()), id: \.offset) { _, ex in
                    HStack(alignment: .top, spacing: 6) {
                        Text("[\(InputScene(rawValue: ex.sceneRaw)?.displayName ?? ex.sceneRaw)]")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("\(ex.modelOutput) → \(ex.userFinal)")
                            .font(.system(size: 11))
                            .lineLimit(2)
                        Spacer()
                        Button("删除") {
                            VoiceProfileStore.shared.removeEditExample(ex)
                            reloadFromStore()
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10.5))
                    }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Button("导入画像…") { importProfile() }
                    .controlSize(.small)
                Button("导出画像…") { exportProfile() }
                    .controlSize(.small)
                Spacer()
                Button("清空语音学习数据") {
                    VoiceProfileStore.shared.resetAll()
                    reloadFromStore()
                    statusMessage = "已清空全部语音个性化数据。"
                }
                .controlSize(.small)
                .foregroundStyle(.red)
            }
        }
    }

    // MARK: - Helpers

    private func sectionCard<Content: View>(
        title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
            }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func statPill(label: String, value: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    private func reloadFromStore() {
        glossary = VoiceProfileStore.shared.glossary
        corrections = VoiceProfileStore.shared.corrections
        pendingPromotions = VoiceProfileStore.shared.pendingPromotions
        examples = VoiceProfileStore.shared.recentExamples(limit: 20).reversed()
        styleSummary = VoiceProfileStore.shared.learnedStyleSummary.joined(separator: "\n")
        appOverrides = VoiceProfileStore.shared.appStyleOverrides
        editingRules = VoiceProfileStore.shared.styleRules(for: selectedScene)
        typingTermCount = PersonalRanking.shared.personalTermCount
        nameCount = NameSourceStore.shared.nameCount
        reloadTrendingState()
    }

    private func reloadTrendingState() {
        trendingEnabled = UserPrefs.trendingHotwordsEnabled
        let snap = TrendingHotwordsStore.shared.snapshot()
        applyTrendingSnapshot(snap)
    }

    private func applyTrendingSnapshot(_ snap: TrendingHotwordsSnapshot) {
        trendingItems = snap.items
        trendingUpdatedAt = snap.updatedAt
        trendingSourceCounts = snap.sourceCounts
        isRefreshingTrending = snap.isRefreshing
    }

    private func exportProfile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "liquid-voice-profile.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try VoiceProfileStore.shared.exportJSONData()
            try data.write(to: url, options: .atomic)
            statusMessage = "已导出到 \(url.lastPathComponent)。"
        } catch {
            statusMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func importProfile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            let count = try VoiceProfileStore.shared.importJSONData(data, merge: true)
            reloadFromStore()
            statusMessage = "已合并导入 \(count) 项个性化数据。"
        } catch {
            statusMessage = "导入失败：\(error.localizedDescription)"
        }
    }

    @MainActor
    static func renderPreviewPNG(to path: String) -> Bool {
        let sampleView = PersonalizationTabView(
            scrollable: false,
            glossary: ["LiquidIME", "AFM3", "SpeechAnalyzer", "Rime"],
            corrections: ["瑞姆": "Rime", "章伟": "张伟"],
            pendingPromotions: [
                VoiceProfileStore.PromotionCandidate(wrong: "艾夫艾姆", right: "AFM", count: 1)
            ],
            examples: [
                VoiceEditExample(
                    rawText: "打开瑞姆配置",
                    modelOutput: "打开瑞姆配置",
                    userFinal: "打开Rime配置",
                    sceneRaw: "code"
                )
            ],
            styleSummary: "口语自然不加句末句号\n技术术语保留英文原词",
            appOverrides: [
                "com.tencent.xinwechat": VoiceStyleRules(tone: .casual, stripTrailingPeriod: true, cjkLatinSpacing: true, autoListFormatting: false)
            ],
            editingRules: VoiceStylePreset.casualChat.rules,
            typingTermCount: 42,
            nameCount: 120,
            trendingEnabled: true,
            trendingItems: [
                TrendingHotwordItem(term: "安东内利", score: 128, sources: ["wiki_zh", "baseline"]),
                TrendingHotwordItem(term: "DeepSeek-V4.1", score: 120, sources: ["huggingface", "ithome"]),
                TrendingHotwordItem(term: "Qwen4", score: 112, sources: ["huggingface"]),
                TrendingHotwordItem(term: "尊界V800", score: 108, sources: ["baidu_realtime", "douyin", "bilibili"]),
                TrendingHotwordItem(term: "复仇者联盟", score: 96, sources: ["wiki_zh", "douyin"]),
                TrendingHotwordItem(term: "vibecoding", score: 86, sources: ["v2ex"]),
            ],
            trendingUpdatedAt: Date(),
            trendingSourceCounts: ["baidu_phrase": 30, "baidu_realtime": 30, "bilibili": 30, "douyin": 30, "ithome": 20, "v2ex": 10, "huggingface": 25],
            statusMessage: "示例预览：所有数据仅存于本机。"
        )
        .frame(width: 640)
        .background(Color(nsColor: .windowBackgroundColor))

        let renderer = ImageRenderer(content: sampleView)
        renderer.scale = 2
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            return false
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            return true
        } catch {
            return false
        }
    }
}
