import AppKit
import Foundation

enum UpdateChecker {
    private static let latestReleaseURL = URL(string: "https://api.github.com/repos/gnawlrak/LiquidIME/releases/latest")!
    private static let releasesPageURL = URL(string: "https://github.com/gnawlrak/LiquidIME/releases")!

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let html_url: String
        let body: String?
    }

    static var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.3.0"
    }

    static func parseVersion(_ raw: String) -> [Int] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("v") || cleaned.hasPrefix("V") {
            cleaned.removeFirst()
        }
        if let dash = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dash])
        }
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        let lhs = parseVersion(candidate)
        let rhs = parseVersion(current)
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let l = i < lhs.count ? lhs[i] : 0
            let r = i < rhs.count ? rhs[i] : 0
            if l != r { return l > r }
        }
        return false
    }

    static func checkInteractive() {
        var request = URLRequest(url: latestReleaseURL, timeoutInterval: 10)
        request.setValue("LiquidIME/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        URLSession.shared.dataTask(with: request) { data, _, error in
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                if let error {
                    showAlert(
                        title: "检查更新失败",
                        message: "无法连接到 GitHub Releases：\(error.localizedDescription)",
                        downloadURL: releasesPageURL
                    )
                    return
                }
                guard let data,
                      let release = try? JSONDecoder().decode(GitHubRelease.self, from: data) else {
                    showAlert(
                        title: "检查更新失败",
                        message: "未解析到有效的版本信息，可前往 GitHub Releases 页面查看。",
                        downloadURL: releasesPageURL
                    )
                    return
                }

                let current = currentVersion
                if isNewer(release.tag_name, than: current) {
                    let targetURL = URL(string: release.html_url) ?? releasesPageURL
                    let notes = (release.body ?? "")
                        .split(whereSeparator: \.isNewline)
                        .prefix(4)
                        .joined(separator: "\n")
                    let detail = notes.isEmpty ? "" : "\n\n\(notes)"
                    showAlert(
                        title: "发现新版本 \(release.tag_name)",
                        message: "当前版本：\(current)\(detail)",
                        downloadURL: targetURL,
                        primaryButton: "前往下载"
                    )
                } else {
                    showAlert(
                        title: "已是最新版本",
                        message: "当前版本 \(current) 已是最新（远端最新：\(release.tag_name)）。",
                        downloadURL: nil
                    )
                }
            }
        }.resume()
    }

    private static func showAlert(
        title: String,
        message: String,
        downloadURL: URL?,
        primaryButton: String = "打开页面"
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        if downloadURL != nil {
            alert.addButton(withTitle: primaryButton)
            alert.addButton(withTitle: "关闭")
        } else {
            alert.addButton(withTitle: "好")
        }
        let response = alert.runModal()
        if let downloadURL, response == .alertFirstButtonReturn {
            NSWorkspace.shared.open(downloadURL)
        }
    }
}
