import Foundation

/// 输入场景分类：按宿主应用识别当前输入语境，用于克制调节候选、emoji 抑制与 AI 提示词。
public enum InputScene: String, CaseIterable, Sendable {
    case code
    case chat
    case document
    case browser
    case general

    public var displayName: String {
        switch self {
        case .code: return "编程"
        case .chat: return "聊天"
        case .document: return "文档"
        case .browser: return "浏览器"
        case .general: return "通用"
        }
    }

    /// 传给端侧/云端 FM 的单句克制场景提示；`.browser` 与 `.general` 不额外附加。
    public var fmHint: String? {
        switch self {
        case .code:
            return "当前为编程/终端环境，优先考虑技术术语与简洁表达。"
        case .chat:
            return "当前为即时聊天环境，优先自然口语与常用短语。"
        case .document:
            return "当前为文档/邮件写作环境，优先书面语与通顺长句。"
        case .browser, .general:
            return nil
        }
    }

    /// 编程/文档场景的常规拼音输入下抑制 emoji 噪声（仅明确偏好或完整短语除外）。
    public var suppressEmojiOnNormalInput: Bool {
        switch self {
        case .code, .document: return true
        case .chat, .browser, .general: return false
        }
    }

    /// 上下文热词在候选条最多占用的位置数。
    public var hotwordLimit: Int {
        switch self {
        case .general: return 1
        case .code, .chat, .document, .browser: return 2
        }
    }
}

public enum SceneRouter {
    private static let codeBundleIDs: Set<String> = [
        "com.apple.dt.xcode",
        "com.microsoft.vscode",
        "com.todesktop.230313mzl4w4u92",
        "dev.zed.zed",
        "com.sublimetext.4",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.panic.nova",
        "abnerworks.typora",
    ]

    private static let chatBundleIDs: Set<String> = [
        "com.tencent.xinwechat",
        "com.alibaba.dingtalkmac",
        "com.tinyspeck.slackmacgap",
        "com.hnc.discord",
        "com.apple.mobilesms",
        "ru.keepcoder.telegram",
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.tencent.qq",
        "com.tencent.weworkmac",
    ]

    private static let documentBundleIDs: Set<String> = [
        "com.apple.notes",
        "com.apple.iwork.pages",
        "com.microsoft.word",
        "md.obsidian",
        "notion.id",
        "net.shinyfrog.bear",
        "com.apple.mail",
        "com.apple.textedit",
        "com.ulyssesapp.mac",
    ]

    private static let browserBundleIDs: Set<String> = [
        "com.apple.safari",
        "com.google.chrome",
        "company.thebrowser.browser",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "com.brave.browser",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
    ]

    public static func scene(for bundleIdentifier: String?) -> InputScene {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return .general
        }
        let lower = raw.lowercased()
        if codeBundleIDs.contains(lower) || lower.hasPrefix("com.jetbrains.") {
            return .code
        }
        if chatBundleIDs.contains(lower) {
            return .chat
        }
        if documentBundleIDs.contains(lower) {
            return .document
        }
        if browserBundleIDs.contains(lower) {
            return .browser
        }
        return .general
    }

    public static func effectiveScene(for bundleIdentifier: String?) -> InputScene {
        guard UserPrefs.sceneRoutingEnabled else { return .general }
        return scene(for: bundleIdentifier)
    }
}
