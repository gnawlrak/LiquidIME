import AppKit
import Foundation
import RimeKit

enum DependencyChecker {
    struct StatusReport {
        let rime: RimeDependencyReport
        let hasCharMeta: Bool
        let hasLexicon: Bool
        let hasCoreMLModel: Bool

        var allHealthy: Bool {
            rime.isHealthy && hasCharMeta && hasLexicon && hasCoreMLModel
        }

        var summaryText: String {
            var lines: [String] = []
            lines.append("\(rime.librimeLoaded ? "✓" : "✗") librime 引擎")
            lines.append("\(rime.sharedDefaultYamlExists ? "✓" : "✗") Rime 共享词库 (\(rime.sharedDirPath))")
            lines.append("\(rime.userDirWritable ? "✓" : "✗") Rime 用户目录 (\(rime.userDirPath))")
            lines.append("\(hasCharMeta ? "✓" : "✗") 汉字元数据 char-meta.tsv")
            lines.append("\(hasLexicon ? "✓" : "✗") 本地解码词库 lexicon.tsv")
            lines.append("\(hasCoreMLModel ? "✓" : "✗") CoreML 重排模型 LiquidRanker")
            if !rime.sharedDefaultYamlExists {
                lines.append("\n提示：请运行 scripts/setup_rime.sh 下载或部署雾凇拼音共享词库。")
            }
            return lines.joined(separator: "\n")
        }
    }

    static func check() -> StatusReport {
        let bundle = Bundle.main
        let hasCharMeta = bundle.url(forResource: "char-meta", withExtension: "tsv") != nil
        let hasLexicon = bundle.url(forResource: "lexicon", withExtension: "tsv") != nil
        let hasModel = bundle.url(forResource: "LiquidRanker", withExtension: "mlmodelc") != nil
        return StatusReport(
            rime: RimeEngine.shared.dependencyReport(),
            hasCharMeta: hasCharMeta,
            hasLexicon: hasLexicon,
            hasCoreMLModel: hasModel
        )
    }

    @MainActor
    static func showAlert() {
        let report = check()
        let alert = NSAlert()
        alert.alertStyle = report.allHealthy ? .informational : .warning
        alert.messageText = report.allHealthy ? "Liquid 依赖检查正常" : "检测到部分依赖缺失"
        alert.informativeText = report.summaryText
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
