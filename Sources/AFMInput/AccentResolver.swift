import AppKit
import SwiftUI

/// 宿主 App 的主题强调色。
/// 优先级：App 资源目录里的 AccentColor / Info.plist 的 NSAccentColorName → 系统 App 实测兜底表
/// → 系统“主题色”（NSColor.controlAccentColor）→ `#0091FF` 硬回退。
/// 结果按 bundle id 缓存；系统主题色变化时 refresh() 重新解析当前 fallback。
final class AccentStore: ObservableObject {
    static let shared = AccentStore()

    static let fallback = NSColor(srgbRed: 0, green: 145.0 / 255.0, blue: 1, alpha: 1)

    @Published private(set) var color = Color(nsColor: NSColor.controlAccentColor)
    @Published private(set) var usesDarkText = false

    private enum Resolved {
        case accent(NSColor)
        case system
    }

    private var cache: [String: Resolved] = [:]
    private var currentID: String?
    private var colorObserver: NSObjectProtocol?
    private var systemColorsObserver: NSObjectProtocol?

    private init() {
        // 系统设置 → 外观 → 颜色（Multicolor / 蓝 / 紫 / 粉 / 红 / 橙 / 黄 / 绿 / 石墨）。
        // 这个变更不会触发明暗外观通知，必须单独监听；否则常驻的输入法进程会一直用启动时的颜色。
        colorObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleColorPreferencesChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in
                self?.refreshSystemColor()
            }
        // 部分系统版本通过 AppKit 广播系统颜色变化；未公开发布，但监听无副作用。
        systemColorsObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name("NSSystemColorsDidChangeNotification"),
            object: nil, queue: .main) { [weak self] _ in
                self?.refreshSystemColor()
            }
    }

    func update(bundleIdentifier identifier: String?) {
        guard let identifier, !identifier.isEmpty else {
            apply(.system)
            return
        }
        if identifier == currentID {
            apply(cache[identifier] ?? .system)
            return
        }
        currentID = identifier
        if let cached = cache[identifier] {
            apply(cached)
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let resolved = Self.resolve(identifier)
            self.cache[identifier] = resolved
            if self.currentID == identifier {
                self.apply(resolved)
            }
        }
    }

    func refresh() {
        if let identifier = currentID, let cached = cache[identifier] {
            apply(cached)
        } else {
            apply(.system)
        }
    }

    /// 系统 Color 变化时使用：静态的系统 App 兜底色直接复用；宿主 Asset 里的 AccentColor
    /// 可能是跟随系统主题色的动态颜色，清掉缓存后重新从 bundle 解析，避免常驻进程拿旧色。
    func refreshSystemColor() {
        guard let identifier = currentID else {
            apply(.system)
            return
        }
        if let known = Self.knownAccents[identifier] {
            apply(.accent(known))
            return
        }
        let resolved = Self.resolve(identifier)
        cache[identifier] = resolved
        apply(resolved)
    }

    private func apply(_ resolved: Resolved) {
        switch resolved {
        case .accent(let nsColor):
            color = Color(nsColor: nsColor)
            usesDarkText = Self.isLight(nsColor)
        case .system:
            let accent = NSColor.controlAccentColor
            color = Color(nsColor: accent)
            usesDarkText = Self.isLight(accent)
        }
    }

    private static func isLight(_ color: NSColor) -> Bool {
        guard let rgb = color.usingColorSpace(.sRGB) else { return false }
        let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
        return luminance > 0.62
    }

    private static func resolve(_ identifier: String) -> Resolved {
        if let known = knownAccents[identifier] {
            return .accent(known)
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier),
              let bundle = Bundle(url: appURL) else {
            return .system
        }
        let name = (bundle.infoDictionary?["NSAccentColorName"] as? String) ?? "AccentColor"
        if let color = NSColor(named: name, bundle: bundle) {
            return .accent(color)
        }
        return .system
    }

    private static let knownAccents: [String: NSColor] = [
        "com.apple.mail": NSColor(srgbRed: 0.0, green: 0.48, blue: 1.0, alpha: 1),
        "com.apple.Notes": NSColor(srgbRed: 0.90, green: 0.72, blue: 0.10, alpha: 1),
        "com.apple.freeform": NSColor(srgbRed: 0.0, green: 0.78, blue: 0.75, alpha: 1),
        "com.apple.reminders": NSColor(srgbRed: 1.0, green: 0.58, blue: 0.0, alpha: 1),
        "com.apple.iCal": NSColor(srgbRed: 1.0, green: 0.23, blue: 0.19, alpha: 1),
        "com.apple.Music": NSColor(srgbRed: 0.98, green: 0.14, blue: 0.24, alpha: 1),
        "com.apple.podcasts": NSColor(srgbRed: 0.60, green: 0.20, blue: 0.80, alpha: 1),
        "com.apple.MobileSMS": NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1),
        "com.apple.FaceTime": NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1),
        "com.apple.Maps": NSColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1),
        "com.apple.dt.Xcode": NSColor(srgbRed: 0.08, green: 0.49, blue: 0.98, alpha: 1),
        "com.microsoft.VSCode": NSColor(srgbRed: 0.0, green: 0.48, blue: 0.80, alpha: 1),
        "com.google.Chrome": NSColor(srgbRed: 0.26, green: 0.52, blue: 0.96, alpha: 1),
        "company.thebrowser.Browser": NSColor(srgbRed: 0.98, green: 0.36, blue: 0.10, alpha: 1),
        "com.tinyspeck.slackmacgap": NSColor(srgbRed: 0.38, green: 0.22, blue: 0.53, alpha: 1),
        "com.hnc.Discord": NSColor(srgbRed: 0.35, green: 0.40, blue: 0.95, alpha: 1)
    ]
}
