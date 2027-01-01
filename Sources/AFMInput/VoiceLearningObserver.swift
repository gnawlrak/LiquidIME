import AppKit
import ApplicationServices
import Foundation
import IMECore
import InputMethodKit

/// 三层自适应语音学习闭环观察器：
/// - 显式学习：`⌥Z` 还原为原始转写时记录反馈
/// - 双检查点隐式观察：上屏后 2.5s 与 6.0s 读取 AX（或 IMK 客户端回退），支持首字修改的尾锚匹配
/// - 晋升可见反馈：自动晋升纠错词条或记录改写时回调 `onLearnedNotice`
/// - 支持自动与手动触发本地 AFM3 归纳个人语气风格摘要
final class VoiceLearningObserver {
    static let shared = VoiceLearningObserver()

    var onLearnedNotice: (@MainActor (String) -> Void)?

    private var pendingTimers: [DispatchWorkItem] = []

    private init() {}

    func recordExplicitUndoToRaw(record: VoiceSessionController.VoiceCommitRecord) {
        guard UserPrefs.voiceAdaptiveLearning,
              PrivacyGuard.allowsPersonalLearning(hostBundleID: record.hostBundleID) else {
            return
        }
        cancelPending()
        let promoted = VoiceProfileStore.shared.recordEdit(
            raw: record.rawText,
            modelOutput: record.finalText,
            userFinal: record.rawText,
            scene: record.scene,
            hostBundleID: record.hostBundleID
        )
        notifyLearned(promoted: promoted)
        DebugLog.log("语音学习[显式还原]: '\(record.finalText)' -> '\(record.rawText)'")
        refreshStyleSummaryIfNeeded()
    }

    func scheduleObservation(for record: VoiceSessionController.VoiceCommitRecord, client: IMKTextInput? = nil) {
        cancelPending()
        guard UserPrefs.voiceAdaptiveLearning,
              PrivacyGuard.allowsPersonalLearning(hostBundleID: record.hostBundleID),
              !record.finalText.isEmpty,
              record.finalText.count <= 200 else {
            return
        }

        let initialHost = record.hostBundleID
        weak let weakClient = client
        var captured = false

        for delay in [2.5, 6.0] {
            let work = DispatchWorkItem { [weak self] in
                guard let self, !captured else { return }
                let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                guard frontBundle == initialHost else {
                    self.cancelPending()
                    return
                }
                guard PrivacyGuard.allowsContextAccess(hostBundleID: frontBundle) else {
                    return
                }
                let nearby = Self.readFocusedContextTail() ?? Self.readIMKClientTail(weakClient)
                guard let nearby, !nearby.isEmpty else { return }
                // 若原输出仍在光标前，说明用户暂未修改
                if nearby.hasSuffix(record.finalText) || nearby.contains(record.finalText) {
                    return
                }
                guard let editedSlice = Self.extractEditedSlice(nearby: nearby, original: record.finalText) else {
                    return
                }
                captured = true
                self.cancelPending()
                let promoted = VoiceProfileStore.shared.recordEdit(
                    raw: record.rawText,
                    modelOutput: record.finalText,
                    userFinal: editedSlice,
                    scene: record.scene,
                    hostBundleID: record.hostBundleID
                )
                self.notifyLearned(promoted: promoted)
                DebugLog.log("语音学习[隐式微调]: '\(record.finalText)' -> '\(editedSlice)'")
                self.refreshStyleSummaryIfNeeded()
            }
            pendingTimers.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func refreshStyleSummaryNow(completion: (@MainActor ([String]) -> Void)? = nil) {
        let samples = VoiceProfileStore.shared.recentExamples(limit: 12)
        guard !samples.isEmpty else {
            if let completion {
                Task { @MainActor in completion([]) }
            }
            return
        }
        Task.detached(priority: .utility) {
            let summary = await VoicePostProcessor.shared.summarizeStyle(from: samples)
            if !summary.isEmpty {
                VoiceProfileStore.shared.updateStyleSummary(summary)
                DebugLog.log("语音风格画像更新: \(summary.joined(separator: " | "))")
            }
            if let completion {
                await MainActor.run { completion(summary) }
            }
        }
    }

    private func refreshStyleSummaryIfNeeded() {
        guard VoiceProfileStore.shared.shouldRefreshSummary else { return }
        refreshStyleSummaryNow()
    }

    private func cancelPending() {
        for item in pendingTimers { item.cancel() }
        pendingTimers.removeAll()
    }

    private func notifyLearned(promoted: (wrong: String, right: String)?) {
        let notice = promoted.map { "✦ 已记住纠错：\($0.wrong) → \($0.right)" } ?? "✦ 已记录本次改写偏好"
        Task { @MainActor [weak self] in
            self?.onLearnedNotice?(notice)
        }
    }

    /// 先按前缀锚定提取修改切片；若用户修改了句首词导致前缀失配，再回退按后缀锚定反向截取。
    /// 严防「退格删除半截错字」（如 `"Attention 还在工作吗？" -> "Atte"`）被当成学习样本污染 Few-Shot。
    static func extractEditedSlice(nearby: String, original: String) -> String? {
        guard !nearby.isEmpty, !original.isEmpty else { return nil }
        let anchorLen = min(4, original.count)
        let maxLenDelta = 24

        func isValidSlice(_ candidate: String) -> Bool {
            guard !candidate.isEmpty, candidate != original else { return false }
            guard abs(candidate.count - original.count) <= maxLenDelta else { return false }
            // 拒绝退格前缀截断（例如用户正在删掉错误转写）
            if original.hasPrefix(candidate) && candidate.count < max(2, Int(Double(original.count) * 0.65)) {
                return false
            }
            if original.count > 4 && Double(candidate.count) < Double(original.count) * 0.50 {
                return false
            }
            return candidate.count >= 2
        }

        // 1. 前缀锚定（改句中/句尾）
        let prefixAnchor = String(original.prefix(anchorLen))
        if let range = nearby.range(of: prefixAnchor, options: .backwards) {
            let rawSlice = String(nearby[range.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let clipped = trimAtBoundaryAfter(rawSlice, expectedLen: original.count)
            if isValidSlice(clipped) {
                return clipped
            }
        }

        // 2. 后缀锚定回退（改句首词）
        guard original.count >= 4 else { return nil }
        let suffixAnchor = String(original.suffix(anchorLen))
        if let range = nearby.range(of: suffixAnchor, options: .backwards) {
            let endIdx = range.upperBound
            let lookbackLimit = min(nearby.distance(from: nearby.startIndex, to: endIdx), original.count + 16)
            let startIdx = nearby.index(endIdx, offsetBy: -lookbackLimit)
            let window = String(nearby[startIdx..<endIdx])
            let trimmed: String
            if let nl = window.lastIndex(where: { $0 == "\n" || $0 == "。" || $0 == "！" || $0 == "？" }) {
                trimmed = String(window[window.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                trimmed = window.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if isValidSlice(trimmed) {
                return trimmed
            }
        }
        return nil
    }

    private static func trimAtBoundaryAfter(_ slice: String, expectedLen: Int) -> String {
        if slice.count <= expectedLen + 4 { return slice }
        if let nl = slice.firstIndex(of: "\n") {
            let firstLine = String(slice[..<nl]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !firstLine.isEmpty { return firstLine }
        }
        return slice
    }

    private static func readFocusedContextTail() -> String? {
        guard AXIsProcessTrusted(), !PrivacyGuard.isSecureInputActive() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focusedRef = focused,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else { return nil }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let text = valueRef as? String, !text.isEmpty else {
            return nil
        }
        return String(text.suffix(260))
    }

    private static func readIMKClientTail(_ client: IMKTextInput?) -> String? {
        guard let client, !PrivacyGuard.isSecureInputActive() else { return nil }
        let sel = client.selectedRange()
        guard sel.location != NSNotFound, sel.location > 0 else { return nil }
        let length = min(220, sel.location)
        let range = NSRange(location: sel.location - length, length: length)
        return client.attributedSubstring(from: range)?.string
    }
}
