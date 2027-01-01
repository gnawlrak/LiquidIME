import Foundation

/// 用户设置:由 AFM拼音.app(GUI) 写入 IME 域(moe.bemly.inputmethod.AfmIME,即本进程的
/// UserDefaults.standard 域),输入法侧现读现判——每次按键/查询时重新求值,cfprefsd 的跨进程
/// 失效保证外部改动即时生效。键名与 AFMApp 设置页逐字一致——两边都要改。
public enum UserPrefs {
    private static func bool(_ key: String, default def: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? def
    }

    /// 英文直通模式【休眠 2026-12-17】——Shift 中英切换已按用户要求删除,Liquid 只保留中文输入;
    /// 英文改用 CapsLock 切系统输入源(ABC)。属性保留仅为兼容旧设置域里的键,无任何接线
    public static var englishMode: Bool { bool("AFMEnglishMode", default: false) }
    /// 模糊拼音 zh/z、ch/c、sh/s + 前后鼻音(默认开;关 = 只认精确拼音)
    public static var fuzzyPinyin: Bool {
        get { bool("AFMFuzzyPinyin", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "AFMFuzzyPinyin") }
    }
    /// 模糊音逐对开关:启用的模糊对 id 集合(规则行目录在 RimeKit.RimeEngine.fuzzyPairCatalog,
    /// 两边各自持有一份默认/全量 id,自测保证一致)。默认开 = 平翘舌×3 + n-l + 前后鼻音×3
    public static let fuzzyPairDefaults: Set<String> = ["zh", "ch", "sh", "nl", "an", "en", "ing"]
    public static let fuzzyPairIDs: Set<String> = [
        "zh", "ch", "sh", "nl", "an", "en", "ing", "fh", "rl", "gk", "wanghuang", "ongun",
    ]
    public static var fuzzyPairs: Set<String> {
        get {
            guard let raw = UserDefaults.standard.stringArray(forKey: "AFMFuzzyPairs") else {
                return fuzzyPairDefaults
            }
            return Set(raw).intersection(fuzzyPairIDs)
        }
        set {
            UserDefaults.standard.set(newValue.intersection(fuzzyPairIDs).sorted(),
                                      forKey: "AFMFuzzyPairs")
        }
    }
    /// 中文模式全角标点映射(默认开;关 = 标点半角原样直通)
    public static var fullWidthPunct: Bool {
        get { bool("AFMFullWidthPunct", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "AFMFullWidthPunct") }
    }
    /// FM 增强:候选重排 + 整句预测(默认开;关 = 纯词典,不占位不转圈)
    public static var fmEnhance: Bool {
        get { bool("AFMFMEnhance", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "AFMFMEnhance") }
    }
    /// 繁體输出（对应 Rime `simplification` option；默认关）
    public static var simplification: Bool {
        get { bool("LiquidSimplification", default: false) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidSimplification") }
    }
    /// 按应用记忆中英文状态【休眠 2026-12-17】——应用级英文切换已随 Shift 中英删除一起拆除
    /// (updateAppOptions/apply 记录/菜单项/设置行全下线);属性与 preferredAsciiMode 保留为休眠 API,
    /// PrivacyAndFeatureSelfTest 仍覆盖其存储逻辑
    public static var perAppModeEnabled: Bool {
        get { bool("LiquidPerAppMode", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidPerAppMode") }
    }
    /// 同步后端选择（"" 自动 / "none" / "icloud" / "gbrain"）
    public static var syncBackendID: String {
        get { UserDefaults.standard.string(forKey: "LiquidSyncBackend") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidSyncBackend") }
    }
    /// 窗口上下文热词（仅内存，受 PrivacyGuard 黑名单与安全输入态保护；默认开）
    public static var windowHotwordsEnabled: Bool {
        get { bool("LiquidWindowHotwords", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidWindowHotwords") }
    }
    /// 剪贴板热词（自动跳过密码与敏感类型，仅内存；默认开）
    public static var clipboardHotwordsEnabled: Bool {
        get { bool("LiquidClipboardHotwords", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidClipboardHotwords") }
    }
    /// 联网热词（仅单向拉取公开热榜与科技/AI热词，绝不上传用户输入；默认开）
    public static var trendingHotwordsEnabled: Bool {
        get { bool("LiquidTrendingHotwords", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidTrendingHotwords") }
    }
    /// 联网热词刷新间隔（小时，1...48；默认 6 小时）
    public static var trendingHotwordsRefreshHours: Int {
        get {
            let stored = UserDefaults.standard.object(forKey: "LiquidTrendingHotwordsRefreshHours") as? Int
            return max(1, min(48, stored ?? 6))
        }
        set { UserDefaults.standard.set(max(1, min(48, newValue)), forKey: "LiquidTrendingHotwordsRefreshHours") }
    }
    /// 场景化路由（按编程/聊天/文档自动微调候选与 AI 提示；默认开）
    public static var sceneRoutingEnabled: Bool {
        get { bool("LiquidSceneRouting", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidSceneRouting") }
    }
    /// 语音输入总开关（默认开）
    public static var voiceEnabled: Bool {
        get { bool("LiquidVoiceEnabled", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceEnabled") }
    }
    /// 语音触发方式（默认 F5 短按 + 长按右 Option 并行）
    public static var voiceTriggerMode: VoiceTriggerMode {
        get {
            let raw = UserDefaults.standard.string(forKey: "LiquidVoiceTriggerMode") ?? ""
            return VoiceTriggerMode(rawValue: raw) ?? .f5AndRightOption
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "LiquidVoiceTriggerMode") }
    }
    /// 默认语音处理模式（默认智能润色）
    public static var voiceDefaultMode: VoiceMode {
        get {
            let raw = UserDefaults.standard.string(forKey: "LiquidVoiceDefaultMode") ?? ""
            return VoiceMode(rawValue: raw) ?? .polish
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "LiquidVoiceDefaultMode") }
    }
    /// 语音识别语言（auto / zh-CN / zh-TW / en-US；默认 auto 以支持中英混说）
    public static var voiceLocaleID: String {
        get { UserDefaults.standard.string(forKey: "LiquidVoiceLocaleID") ?? "auto" }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceLocaleID") }
    }
    /// 语音上屏风格（默认悬浮胶囊实时预览 + 松手自动上屏，可在设置切回光标实时内联）
    public static var voiceInputStyle: VoiceInputStyle {
        get {
            let raw = UserDefaults.standard.string(forKey: "LiquidVoiceInputStyle")
            return VoiceInputStyle.fromStored(raw)
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "LiquidVoiceInputStyle") }
    }
    /// 本地语音润色后端（自动优先本地 MLX -> Ollama -> AFM3）
    public static var voicePolishEngine: VoicePolishEngine {
        get {
            let raw = UserDefaults.standard.string(forKey: "LiquidVoicePolishEngine") ?? ""
            return VoicePolishEngine(rawValue: raw) ?? .auto
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "LiquidVoicePolishEngine") }
    }
    /// 本地 MLX 润色模型 ID
    public static var voiceMLXPolishModel: String {
        get { UserDefaults.standard.string(forKey: "LiquidVoiceMLXPolishModel") ?? "mlx-community/Qwen3-4B-Instruct-2507-4bit" }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceMLXPolishModel") }
    }
    /// 本地 Ollama / OpenAI 兼容端点 Base URL
    public static var voiceLocalOpenAIBaseURL: String {
        get { UserDefaults.standard.string(forKey: "LiquidVoiceLocalOpenAIBaseURL") ?? "http://127.0.0.1:11434/v1" }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceLocalOpenAIBaseURL") }
    }
    /// 本地 Ollama / OpenAI 兼容模型名
    public static var voiceLocalOpenAIModel: String {
        get { UserDefaults.standard.string(forKey: "LiquidVoiceLocalOpenAIModel") ?? "qwen3:4b" }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceLocalOpenAIModel") }
    }
    /// 强制全本地语音模式（开启时即使配置了云端 AI，语音也绝不走网络；默认开）
    public static var voiceForceLocal: Bool {
        get { bool("LiquidVoiceForceLocal", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceForceLocal") }
    }
    /// 语音自适应学习开关（记录特殊词汇/修改样本/语气偏好，受 PrivacyGuard 守卫；默认开）
    public static var voiceAdaptiveLearning: Bool {
        get { bool("LiquidVoiceAdaptiveLearning", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceAdaptiveLearning") }
    }
    /// 语音润色基础超时（2.0–15.0s，默认 5.0s；运行时还会按字数动态增加预算）
    public static var voicePostProcessTimeout: TimeInterval {
        get {
            let val = UserDefaults.standard.object(forKey: "LiquidVoiceTimeout") as? Double ?? 5.0
            return min(15.0, max(2.0, val))
        }
        set {
            UserDefaults.standard.set(min(15.0, max(2.0, newValue)), forKey: "LiquidVoiceTimeout")
        }
    }
    /// 启动时不再自动弹出语音权限引导（默认 false）
    public static var voiceOnboardingDismissed: Bool {
        get { bool("LiquidVoiceOnboardingDismissed", default: false) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoiceOnboardingDismissed") }
    }
    /// 本地语音识别引擎（默认 16GB+ 内存走 Qwen3-ASR 1.7B 8bit，否则 0.6B 8bit）
    public static var voiceASREngine: VoiceASREngine {
        get {
            let raw = UserDefaults.standard.string(forKey: "LiquidVoiceASREngine") ?? ""
            if let matched = VoiceASREngine(rawValue: raw) { return matched }
            return ProcessInfo.processInfo.physicalMemory >= 16_000_000_000
                ? .qwen3ASR1_7B
                : .qwen3ASR0_6B
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "LiquidVoiceASREngine") }
    }
    /// 蓝牙耳机连接时优先使用本机宽频麦克风（音质更清、避免切到低音质 HFP 通话模式）
    public static var voicePreferBuiltInMic: Bool {
        get { bool("LiquidVoicePreferBuiltInMic", default: true) }
        set { UserDefaults.standard.set(newValue, forKey: "LiquidVoicePreferBuiltInMic") }
    }
    /// 用户词频乘法 + 用户词库最高档(默认开;关 = 词典权重原样,学习数据保留)
    public static var userFreq: Bool { bool("AFMUserFreqEnabled", default: true) }
    /// 测试:固定透镜拖拽(droplet-relative-motion 支线移植)——拖拽时水滴钉在屏幕抓取点不动,
    /// 整条候选条(玻璃+字刚体)随手指平移、从水滴下滑过;默认关 = 水滴在条内滑动(kb11 语义)
    public static var dropletFixedLens: Bool { bool("AFMDropletFixedLens", default: false) }
    /// 人名直达/⌥N 排除纯英文名(如 Tom;display 不含 CJK 即视为英文名;默认关 = 不过滤)。
    /// 设置窗口(云端模型窗口的「人名」区)现写现生效
    public static var excludeEnglishNames: Bool {
        get { bool("AFMExcludeEnglishNames", default: false) }
        set { UserDefaults.standard.set(newValue, forKey: "AFMExcludeEnglishNames") }
    }

    /// 候选条字号(13-22,默认 16;仅条态生效——网格几何钉死 28/29,字号动它会破坏滚动闭合)
    public static var candidateFontSize: Int {
        get {
            let value = UserDefaults.standard.object(forKey: "AFMCandidateFontSize") as? Int ?? 16
            return min(22, max(13, value))
        }
        set {
            UserDefaults.standard.set(min(22, max(13, newValue)), forKey: "AFMCandidateFontSize")
        }
    }

    public static let perAppAsciiKey = "LiquidPerAppAsciiOverrides"

    public static let defaultEnglishApps: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.apple.dt.Xcode",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.Zed",
        "com.sublimetext.4",
    ]

    public static func preferredAsciiMode(for bundleID: String?) -> Bool? {
        guard perAppModeEnabled,
              let bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return nil
        }
        let overrides = UserDefaults.standard.dictionary(forKey: perAppAsciiKey) as? [String: Bool] ?? [:]
        if let explicit = overrides[bundleID] {
            return explicit
        }
        if defaultEnglishApps.contains(bundleID) || bundleID.hasPrefix("com.jetbrains.") {
            return true
        }
        return false
    }

    public static func recordAppAsciiMode(_ ascii: Bool, for bundleID: String?) {
        guard perAppModeEnabled,
              let bundleID = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            return
        }
        var overrides = UserDefaults.standard.dictionary(forKey: perAppAsciiKey) as? [String: Bool] ?? [:]
        overrides[bundleID] = ascii
        UserDefaults.standard.set(overrides, forKey: perAppAsciiKey)
    }

    public static func clearPerAppAsciiOverrides() {
        UserDefaults.standard.removeObject(forKey: perAppAsciiKey)
    }
}
