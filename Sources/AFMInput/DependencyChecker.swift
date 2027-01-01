import AppKit
import ApplicationServices
import Foundation
import IMECore
import RimeKit

enum DependencyChecker {
    struct StatusReport {
        let rime: RimeDependencyReport
        let hasCharMeta: Bool
        let hasLexicon: Bool
        let hasCoreMLModel: Bool
        let afm3Available: Bool
        let micAuthorized: Bool
        let inputMonitoringAuthorized: Bool
        let accessibilityAuthorized: Bool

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
            lines.append("\(afm3Available ? "✓" : "○") AFM3 端侧润色模型")
            lines.append("\(micAuthorized ? "✓" : "○") 麦克风权限（首次语音时请求）")
            lines.append("\(inputMonitoringAuthorized ? "✓" : "○") 输入监控权限（F5 短按触发）")
            lines.append("\(accessibilityAuthorized ? "✓" : "○") 辅助功能权限（窗口热词/光标定位）")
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
            hasCoreMLModel: hasModel,
            afm3Available: VoicePostProcessor.shared.isOnDeviceAvailable,
            micAuthorized: AudioCaptureEngine.hasMicrophonePermission,
            inputMonitoringAuthorized: VoiceTriggerMonitor.hasInputMonitoringPermission,
            accessibilityAuthorized: AXIsProcessTrusted()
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
        alert.addButton(withTitle: "打开授权引导…")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            PermissionOnboardingWindowController.shared.show()
        }
    }
}
