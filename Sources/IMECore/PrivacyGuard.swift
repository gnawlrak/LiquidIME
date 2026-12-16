import Carbon
import Foundation

/// AI 上下文采集与云端请求隐私守卫：
/// 1. 系统处于安全输入态（密码框等 `IsSecureEventInputEnabled()`）时，严禁读取上下文、严禁请求云端/端侧 LLM、严禁记录个人词频；
/// 2. 宿主命中敏感应用黑名单（终端、密码管理器及用户自定义列表）时，禁止上下文采集与 LLM 请求。
public enum PrivacyGuard {
    public static let customBlacklistKey = "LiquidPrivacyBlacklist"

    public static let defaultBlockedBundleIDs: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.apple.Passwords",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.Dashlane",
        "com.lastpass.LastPass",
        "com.enpass.Enpass",
    ]

    public static var customBlockedBundleIDs: [String] {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: customBlacklistKey) ?? []
            return normalize(raw)
        }
        set {
            UserDefaults.standard.set(normalize(newValue), forKey: customBlacklistKey)
        }
    }

    public static func resetCustomBlacklist() {
        UserDefaults.standard.removeObject(forKey: customBlacklistKey)
    }

    public static var effectiveBlockedBundleIDs: Set<String> {
        defaultBlockedBundleIDs.union(customBlockedBundleIDs)
    }

    public static var isSecureInputProvider: () -> Bool = {
        IsSecureEventInputEnabled()
    }

    public static func isSecureInputActive() -> Bool {
        isSecureInputProvider()
    }

    public static func isBlockedHost(_ bundleIdentifier: String?) -> Bool {
        guard let raw = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return false
        }
        let lower = raw.lowercased()
        if lower.hasPrefix("com.1password.") || lower.hasPrefix("com.agilebits.onepassword") {
            return true
        }
        return effectiveBlockedBundleIDs.contains { $0.lowercased() == lower }
    }

    public static func allowsContextAccess(hostBundleID: String?) -> Bool {
        !isSecureInputActive() && !isBlockedHost(hostBundleID)
    }

    public static func allowsCloudOrLLM(hostBundleID: String?) -> Bool {
        !isSecureInputActive() && !isBlockedHost(hostBundleID)
    }

    public static func allowsPersonalLearning(hostBundleID _: String?) -> Bool {
        !isSecureInputActive()
    }

    private static func normalize(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
