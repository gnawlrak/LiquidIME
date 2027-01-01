import AppKit
import AVFoundation
import Carbon
import Foundation
import IMECore
import InputMethodKit

/// 语音会话状态机：
/// - 协调 F5 短按 / 长按右 Option / ⌥Space 触发
/// - 按键瞬间同步开麦录制到内存缓冲（含右 Option 预录缓冲），彻底消除首字丢失
/// - 双模式可选：「悬浮胶囊实时预览 + 松手自动上屏（推荐 · 全应用通用）」与「光标处实时内联 + 原地重排」
/// - 上屏前严格校验当前前台 App 与当前输入源；非 Liquid 源（ABC/IDE/终端）或焦点变化时自动无损剪贴板粘贴
/// - 每次成功上屏记录本地语音历史（最多 50 条，受 PrivacyGuard 守卫），并支持 `⌥Z` 5 秒内一键还原原文
final class VoiceSessionController {
    static let shared = VoiceSessionController()

    struct VoiceCommitRecord {
        let rawText: String
        let finalText: String
        let mode: VoiceMode
        let scene: InputScene
        let hostBundleID: String?
        let usedAFM: Bool
        let timestamp: Date
    }

    private(set) var state: VoiceState = .idle
    private(set) var activeMode: VoiceMode = UserPrefs.voiceDefaultMode
    private(set) var lastCommit: VoiceCommitRecord?

    var isActive: Bool {
        switch state {
        case .listening, .processing, .preview:
            return true
        case .idle, .committedHint, .permissionRequired, .error:
            return false
        }
    }

    private let capture = AudioCaptureEngine()
    private let backend = AppleSpeechAnalyzerBackend()
    private weak var activeClient: IMKTextInput?
    private var activeHostBundleID: String?
    private var activeScene: InputScene = .general
    private var currentTranscript = ""
    private var currentLevel: Float = 0
    private var lastMarkedPushAt: TimeInterval = 0
    private var isSplittingSegment = false
    private var hintDismissTimer: DispatchWorkItem?
    private var currentSessionID: UUID?
    private var preCaptureActive = false

    private let autoSplitCharThreshold = 140
    private let autoSplitSilenceSeconds: TimeInterval = 1.4

    private init() {
        VoiceLearningObserver.shared.onLearnedNotice = { [weak self] msg in
            guard let self else { return }
            switch self.state {
            case .idle, .committedHint:
                self.showCommittedHint(msg)
            default:
                break
            }
        }
    }

    // MARK: - 触发入口

    func toggleFromF5(client: IMKTextInput? = nil) {
        switch state {
        case .idle, .committedHint, .permissionRequired, .error:
            beginSession(client: client ?? InputController.lastActiveClient)
        case .listening:
            endListeningAndProcess()
        case .preview(_, let processed, _):
            commitTextAndFinish(processed, raw: currentTranscript, usedAFM: true)
        case .processing:
            break
        }
    }

    /// 右 Option 按下瞬间静默预录，消除 180ms 长按判定窗口带来的首字丢失。
    func prepareHoldPreCapture() {
        guard UserPrefs.voiceEnabled, !isActive, !preCaptureActive else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        do {
            try capture.startImmediateCapture()
            preCaptureActive = true
        } catch {
            preCaptureActive = false
        }
    }

    func cancelHoldPreCapture() {
        guard preCaptureActive, !isActive else { return }
        preCaptureActive = false
        capture.stop()
        capture.clearRecording()
    }

    func beginHoldToTalk(client: IMKTextInput? = nil) {
        switch state {
        case .idle, .committedHint, .permissionRequired, .error:
            beginSession(client: client ?? InputController.lastActiveClient)
        default:
            break
        }
    }

    func endHoldToTalk() {
        if case .listening = state {
            endListeningAndProcess()
        }
    }

    func handleSiriLongPress() {
        cancelHoldPreCapture()
        if case .listening = state {
            DebugLog.log("检测到长按 Siri，安静取消当前 LiquidIME 语音并释麦")
            cancel()
        }
    }

    func cycleMode() {
        activeMode = activeMode.next()
        switch state {
        case .listening(let level, let partial, _):
            updateState(.listening(level: level, partial: partial, mode: activeMode))
            VoicePostProcessor.shared.prewarm(mode: activeMode, scene: activeScene)
        case .preview(let raw, _, _):
            Task { @MainActor in
                await self.reprocessPreview(raw: raw, mode: self.activeMode)
            }
        default:
            break
        }
    }

    func setMode(_ mode: VoiceMode) {
        activeMode = mode
        UserPrefs.voiceDefaultMode = mode
    }

    func cancel() {
        currentSessionID = nil
        preCaptureActive = false
        capture.stop()
        capture.clearRecording()
        clearInlineMarkedText()
        Task { await backend.cancel() }
        updateState(.idle)
    }

    /// 宿主切走/失焦时不再粗暴销毁正在进行中的录音：
    /// 仅清空过期 inline markedText，让用户在松手后仍可通过安全剪贴板粘贴或历史找回。
    func handleHostDeactivated() {
        guard isActive else { return }
        if shouldUseInlineRealtime {
            clearInlineMarkedText()
        }
        activeClient = nil
    }

    func commitOnDeactivate() {
        guard case .listening = state else { return }
        let snapshot = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        currentSessionID = nil
        preCaptureActive = false
        capture.stop()
        capture.clearRecording()
        Task { await backend.cancel() }
        if !snapshot.isEmpty {
            let cleaned = VoiceProfileStore.shared.applyDeterministicCorrections(to: snapshot)
            if canUseIMKClient(activeClient), let client = activeClient {
                client.insertText(cleaned, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                pasteTextSafelyPreservingClipboard(cleaned)
            }
        } else {
            clearInlineMarkedText()
        }
        updateState(.idle)
    }

    /// 重新粘贴最近一条本地语音结果。
    func repasteLastResult() {
        guard let latest = VoiceHistoryStore.shared.latest else { return }
        if canUseIMKClient(InputController.lastActiveClient), let client = InputController.lastActiveClient {
            client.insertText(latest.finalText, replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            pasteTextSafelyPreservingClipboard(latest.finalText)
        }
        showCommittedHint("已重新粘贴上次语音")
    }

    /// 上屏后 5 秒内按 `⌥Z` 一键还原为原始转写文本，并记录到自适应学习引擎。
    func undoLastPolishToRaw(client: IMKTextInput?) -> Bool {
        guard let record = lastCommit,
              Date().timeIntervalSince(record.timestamp) <= 5.0,
              record.finalText != record.rawText else {
            return false
        }
        lastCommit = nil
        let targetClient = client ?? activeClient
        if canUseIMKClient(targetClient), let targetClient,
           replaceLastInsertedText(record.finalText, with: record.rawText, client: targetClient) {
            VoiceLearningObserver.shared.recordExplicitUndoToRaw(record: record)
            showCommittedHint("已还原为原始转写")
            return true
        }
        return false
    }

    func confirmPreviewIfNeeded() -> Bool {
        guard case .preview(let raw, let processed, _) = state else { return false }
        commitTextAndFinish(processed, raw: raw, usedAFM: true)
        return true
    }

    // MARK: - 会话内部流

    private func beginSession(client: IMKTextInput?) {
        guard UserPrefs.voiceEnabled else { return }
        hintDismissTimer?.cancel()
        activeClient = client
        activeHostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? client?.bundleIdentifier()
        activeScene = SceneRouter.effectiveScene(for: activeHostBundleID)
        activeMode = UserPrefs.voiceDefaultMode
        currentTranscript = ""
        currentLevel = 0
        lastMarkedPushAt = 0

        let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
        if micAuth == .denied || micAuth == .restricted {
            cancelHoldPreCapture()
            updateState(.permissionRequired(message: "未授权麦克风，请完成授权引导"))
            scheduleHintDismiss(after: 6.0)
            PermissionOnboardingWindowController.shared.show(highlight: .microphone)
            return
        }

        let sessionID = UUID()
        currentSessionID = sessionID
        updateState(.listening(level: 0, partial: "", mode: activeMode))

        let levelCallback: @Sendable (Float) -> Void = { [weak self] level in
            Task { @MainActor in
                guard let self, self.currentSessionID == sessionID else { return }
                self.currentLevel = level
                if case .listening(_, let partial, let mode) = self.state {
                    self.updateState(.listening(level: level, partial: partial, mode: mode))
                }
            }
        }
        let silenceCallback: @Sendable (TimeInterval) -> Void = { [weak self] silence in
            Task { @MainActor in
                guard let self, self.currentSessionID == sessionID else { return }
                self.checkAutoSplitIfNeeded(silenceSeconds: silence)
            }
        }

        // 零延迟：已授权麦克风时立刻同步开麦（或直接接管右 Option 预录缓冲），绝不等待任何异步准备
        if micAuth == .authorized {
            if preCaptureActive && capture.isCapturing {
                preCaptureActive = false
                capture.updateCallbacks(onLevel: levelCallback, onSilenceElapsed: silenceCallback)
            } else {
                do {
                    try capture.startImmediateCapture(onLevel: levelCallback, onSilenceElapsed: silenceCallback)
                } catch {
                    DebugLog.error("立即启动麦克风失败: \(error.localizedDescription)")
                }
            }
        }

        // 说话同时在后台预热润色引擎与本地 Qwen3-ASR
        DispatchQueue.global(qos: .userInitiated).async { [mode = activeMode, scene = activeScene] in
            VoicePostProcessor.shared.prewarm(mode: mode, scene: scene)
        }
        if UserPrefs.voiceASREngine.isQwen {
            QwenASRLocalClient.shared.ensureRunning(modelID: UserPrefs.voiceASREngine.rawValue)
        }

        Task { @MainActor [self] in
            if micAuth == .notDetermined {
                NSApp.setActivationPolicy(.accessory)
                NSApp.activate(ignoringOtherApps: true)
            }
            let granted = await AudioCaptureEngine.ensureMicrophonePermission()
            guard self.currentSessionID == sessionID else { return }
            guard granted else {
                self.updateState(.permissionRequired(message: "麦克风授权未通过，点击前往引导"))
                self.scheduleHintDismiss(after: 6.0)
                if !UserPrefs.voiceOnboardingDismissed {
                    PermissionOnboardingWindowController.shared.show(highlight: .microphone)
                }
                return
            }

            if !self.capture.isCapturing {
                do {
                    try self.capture.startImmediateCapture(onLevel: levelCallback, onSilenceElapsed: silenceCallback)
                } catch {
                    DebugLog.error("启动麦克风失败: \(error.localizedDescription)")
                    self.updateState(.error("无法启动麦克风：\(error.localizedDescription)"))
                    self.scheduleHintDismiss(after: 2.5)
                    return
                }
            }

            // Apple SpeechAnalyzer 在后台挂载（既提供实时流式草稿，也作为 Qwen3-ASR 异常时的热备）
            let hotwords = self.collectASRHotwords()
            let appleLocaleID = (UserPrefs.voiceLocaleID == "auto") ? "zh-CN" : UserPrefs.voiceLocaleID
            let locale = Locale(identifier: appleLocaleID)
            do {
                try await self.backend.start(
                    locale: locale,
                    contextualStrings: hotwords,
                    capture: self.capture,
                    onPartial: { [weak self] text in
                        guard let self, self.currentSessionID == sessionID else { return }
                        self.handleStreamText(text, isFinal: false)
                    },
                    onFinalSegment: { [weak self] text in
                        guard let self, self.currentSessionID == sessionID else { return }
                        self.handleStreamText(text, isFinal: true)
                    },
                    onLevel: { [weak self] level in
                        guard let self, self.currentSessionID == sessionID else { return }
                        self.currentLevel = level
                        if case .listening(_, let partial, let mode) = self.state {
                            self.updateState(.listening(level: level, partial: partial, mode: mode))
                        }
                    },
                    onSilence: { [weak self] silence in
                        guard let self, self.currentSessionID == sessionID else { return }
                        self.checkAutoSplitIfNeeded(silenceSeconds: silence)
                    },
                    onError: { [weak self] error in
                        guard let self, self.currentSessionID == sessionID else { return }
                        DebugLog.error("Apple 实时草稿中断(不影响 Qwen 定稿): \(error.localizedDescription)")
                    }
                )
            } catch {
                DebugLog.log("Apple 实时草稿未启动(继续录音等待 Qwen 定稿): \(error.localizedDescription)")
            }
        }
    }

    private func handleStreamText(_ text: String, isFinal: Bool) {
        guard case .listening = state else { return }
        currentTranscript = VoiceProfileStore.shared.applyDeterministicCorrections(to: text)
        updateState(.listening(level: currentLevel, partial: currentTranscript, mode: activeMode))

        guard shouldUseInlineRealtime else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if isFinal || now - lastMarkedPushAt >= 0.04 {
            lastMarkedPushAt = now
            pushInlineMarkedText(currentTranscript)
        }
    }

    private func checkAutoSplitIfNeeded(silenceSeconds: TimeInterval) {
        guard case .listening = state,
              shouldUseInlineRealtime,
              !isSplittingSegment,
              currentTranscript.count >= autoSplitCharThreshold,
              silenceSeconds >= autoSplitSilenceSeconds else {
            return
        }
        isSplittingSegment = true
        let segmentRaw = backend.consumeCurrentTranscriptSnapshot()
        currentTranscript = ""
        capture.resetSilenceTimer()
        let host = activeHostBundleID
        let scene = activeScene
        let mode = activeMode
        let hotwords = collectPostProcessHotwords()
        let windowContext = canUseIMKClient(activeClient) ? InputController.contextBeforeCaret(activeClient) : ""

        Task { @MainActor in
            let result = await VoicePostProcessor.shared.process(
                rawTranscript: segmentRaw,
                mode: mode,
                scene: scene,
                hostBundleID: host,
                windowContext: windowContext,
                hotwords: hotwords
            )
            if self.canUseIMKClient(self.activeClient), let client = self.activeClient {
                client.insertText(result.text, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                self.pasteTextSafelyPreservingClipboard(result.text)
            }
            self.isSplittingSegment = false
        }
    }

    private func endListeningAndProcess() {
        let sessionID = currentSessionID
        let mode = activeMode
        let scene = activeScene
        let host = activeHostBundleID
        let snapshotPartial = currentTranscript
        let isInline = (UserPrefs.voiceInputStyle == .inlineRealtime)

        // 立即同步关闭 AVAudioEngine（立刻熄灭橙色麦克风点、蓝牙耳机切回 A2DP 立体声）
        preCaptureActive = false
        capture.stop()
        let wavInfo = capture.exportRecordedWAV()
        updateState(.processing(raw: snapshotPartial, partialOutput: snapshotPartial, mode: mode))

        Task { @MainActor [self] in
            defer {
                if let url = wavInfo?.url {
                    try? FileManager.default.removeItem(at: url)
                }
            }

            let asrHotwords = self.collectASRHotwords()
            let postProcessHotwords = self.collectPostProcessHotwords()
            var usedEngineName = "Apple"
            var raw = snapshotPartial.trimmingCharacters(in: .whitespacesAndNewlines)
            var gotQwenResult = false

            if UserPrefs.voiceASREngine.isQwen, let wavInfo {
                var health = await QwenASRLocalClient.shared.fetchHealth(timeout: 0.25)
                // 若正在冷启加载中，最多等待 1.5s 再决定是否回退
                if health.reachable && !health.ready && health.loading {
                    let deadline = Date().addingTimeInterval(1.5)
                    while Date() < deadline && !health.ready && health.loading {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        health = await QwenASRLocalClient.shared.fetchHealth(timeout: 0.25)
                    }
                }

                if health.ready {
                    let asrTimeout = max(10.0, min(60.0, wavInfo.durationSeconds * 1.2 + 6.0))
                    do {
                        let qwen = try await QwenASRLocalClient.shared.transcribe(
                            wavURL: wavInfo.url,
                            localeID: UserPrefs.voiceLocaleID,
                            hotwords: asrHotwords,
                            timeout: asrTimeout
                        )
                        guard self.currentSessionID == sessionID else { return }
                        if !qwen.text.isEmpty {
                            raw = VoiceProfileStore.shared.applyDeterministicCorrections(to: qwen.text)
                            usedEngineName = UserPrefs.voiceASREngine.shortName
                            gotQwenResult = true
                            Task { await self.backend.cancel(stopCapture: false) }
                            DebugLog.log("Qwen3-ASR 定稿(\(qwen.elapsedMs)ms, dur=\(String(format: "%.2f", wavInfo.durationSeconds))s): '\(raw)'")
                        }
                    } catch {
                        DebugLog.log("Qwen3-ASR 异常，回退 Apple 定稿: \(error.localizedDescription)")
                    }
                } else {
                    DebugLog.log("Qwen3-ASR 未就绪(reachable=\(health.reachable) loading=\(health.loading))，回退 Apple 听写")
                }
            }

            if !gotQwenResult {
                let appleRaw = await self.backend.finishAndCollectFinal(stopCapture: false)
                guard self.currentSessionID == sessionID else { return }
                let trimmedApple = appleRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedApple.isEmpty {
                    raw = VoiceProfileStore.shared.applyDeterministicCorrections(to: trimmedApple)
                }
            }

            guard self.currentSessionID == sessionID else { return }
            guard !raw.isEmpty else {
                self.clearInlineMarkedText()
                self.showCommittedHint("未检测到有效语音")
                return
            }
            self.currentTranscript = raw

            let windowContext = self.canUseIMKClient(self.activeClient) ? InputController.contextBeforeCaret(self.activeClient) : ""
            let result = await VoicePostProcessor.shared.process(
                rawTranscript: raw,
                mode: mode,
                scene: scene,
                hostBundleID: host,
                windowContext: windowContext,
                hotwords: postProcessHotwords,
                timeoutSeconds: UserPrefs.voicePostProcessTimeout,
                onPartial: { partialOutput in
                    guard !isInline else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.currentSessionID == sessionID else { return }
                        if case .processing = self.state {
                            self.updateState(.processing(raw: raw, partialOutput: partialOutput, mode: mode))
                        }
                    }
                }
            )
            guard self.currentSessionID == sessionID else { return }

            // 两种模式（悬浮胶囊实时预览 / 光标处实时内联）都在松手润色完成后自动上屏
            self.commitTextAndFinish(
                result.text,
                raw: raw,
                usedAFM: result.usedAFM,
                timedOut: result.timedOut,
                engineName: usedEngineName,
                polishEngineName: result.backendName
            )
        }
    }

    private func reprocessPreview(raw: String, mode: VoiceMode) async {
        updateState(.processing(raw: raw, partialOutput: raw, mode: mode))
        let result = await VoicePostProcessor.shared.process(
            rawTranscript: raw,
            mode: mode,
            scene: activeScene,
            hostBundleID: activeHostBundleID,
            windowContext: canUseIMKClient(activeClient) ? InputController.contextBeforeCaret(activeClient) : "",
            hotwords: collectPostProcessHotwords()
        )
        updateState(.preview(raw: raw, processed: result.text, mode: mode))
    }

    private func commitTextAndFinish(
        _ finalText: String,
        raw: String,
        usedAFM: Bool,
        timedOut: Bool = false,
        engineName: String = "Apple",
        polishEngineName: String = ""
    ) {
        currentSessionID = nil
        capture.clearRecording()
        let record = VoiceCommitRecord(
            rawText: raw,
            finalText: finalText,
            mode: activeMode,
            scene: activeScene,
            hostBundleID: activeHostBundleID,
            usedAFM: usedAFM,
            timestamp: Date()
        )
        lastCommit = record
        VoiceHistoryStore.shared.record(
            rawText: raw,
            finalText: finalText,
            mode: activeMode,
            engineName: engineName,
            polishEngineName: polishEngineName,
            hostBundleID: activeHostBundleID
        )

        if canUseIMKClient(activeClient), let client = activeClient {
            client.insertText(finalText, replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            clearInlineMarkedText()
            pasteTextSafelyPreservingClipboard(finalText)
        }

        VoiceLearningObserver.shared.scheduleObservation(for: record, client: canUseIMKClient(activeClient) ? activeClient : nil)
        let polishLabel = polishEngineName.isEmpty ? "" : " · \(polishEngineName)"
        if timedOut {
            showCommittedHint("✓ 原文已上屏（超时保护）")
        } else if usedAFM && finalText != raw {
            showCommittedHint("✓ 已\(activeMode.badgeText) · \(engineName)\(polishLabel) · ⌥Z 还原")
        } else if engineName != "Apple" {
            showCommittedHint("✓ \(engineName) 已上屏")
        } else {
            updateState(.idle)
        }
    }

    // MARK: - 辅助

    private var shouldUseInlineRealtime: Bool {
        UserPrefs.voiceInputStyle == .inlineRealtime && canUseIMKClient(activeClient)
    }

    /// 严格校验 IMK 句柄是否仍然存活且属于当前前台 App + 当前选中输入源为 LiquidIME，防止往过期/ABC 句柄静默丢字。
    private func canUseIMKClient(_ client: IMKTextInput?) -> Bool {
        guard let client else { return false }
        guard Self.isLiquidInputSourceSelected() else { return false }
        guard let frontID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        if let clientID = client.bundleIdentifier(), !clientID.isEmpty {
            return clientID.caseInsensitiveCompare(frontID) == .orderedSame
        }
        return true
    }

    private static func isLiquidInputSourceSelected() -> Bool {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return false }
        guard let ptr = TISGetInputSourceProperty(src, kTISPropertyBundleID) else { return false }
        let bid = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
        guard let myBID = Bundle.main.bundleIdentifier else { return false }
        return bid == myBID
    }

    /// 传给 ASR（Qwen3-ASR / Apple SpeechAnalyzer）的高置信度精简热词表（≤15 词，不含公开热搜噪声）。
    private func collectASRHotwords() -> [String] {
        var external: [String] = []
        if PrivacyGuard.allowsPersonalLearning(hostBundleID: activeHostBundleID) {
            external.append(contentsOf: PersonalRanking.shared.topPersonalTerms(limit: 5))
            external.append(contentsOf: NameSourceStore.shared.allDisplayNames(limit: 4))
        }
        if PrivacyGuard.allowsContextAccess(hostBundleID: activeHostBundleID) {
            external.append(contentsOf: ContextHotwordStore.shared.allActiveTerms(for: activeHostBundleID, limit: 5))
        }
        return VoiceProfileStore.shared.contextualTerms(merging: external, limit: 15)
    }

    /// 传给 LLM 后处理器的完整候选词池（按同音/去空格归一化匹配，无关词零 token 成本）
    private func collectPostProcessHotwords() -> [String] {
        var combined = collectASRHotwords()
        if UserPrefs.trendingHotwordsEnabled {
            var seen = Set(combined.map { $0.lowercased() })
            for term in TrendingHotwordsStore.shared.allTerms(limit: 1500) {
                if seen.insert(term.lowercased()).inserted {
                    combined.append(term)
                }
            }
        }
        return combined
    }

    private func pushInlineMarkedText(_ text: String) {
        guard let client = activeClient, canUseIMKClient(client), !text.isEmpty else { return }
        let attr = NSMutableAttributedString(string: text, attributes: [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .underlineColor: NSColor.controlAccentColor,
        ])
        let len = attr.length
        client.setMarkedText(
            attr,
            selectionRange: NSRange(location: len, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func clearInlineMarkedText() {
        guard let client = activeClient, canUseIMKClient(client) else { return }
        client.setMarkedText(
            NSAttributedString(),
            selectionRange: NSRange(location: 0, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
    }

    private func replaceLastInsertedText(_ previous: String, with replacement: String, client: IMKTextInput) -> Bool {
        let sel = client.selectedRange()
        if sel.location != NSNotFound, sel.location >= previous.utf16.count {
            let range = NSRange(location: sel.location - previous.utf16.count, length: previous.utf16.count)
            if let existing = client.attributedSubstring(from: range)?.string, existing == previous {
                client.insertText(replacement, replacementRange: range)
                return true
            }
        }
        return false
    }

    private func pasteTextSafelyPreservingClipboard(_ text: String) {
        let pb = NSPasteboard.general
        let savedString = pb.string(forType: .string)
        let savedChangeCount = pb.changeCount + 1
        pb.clearContents()
        pb.setString(text, forType: .string)
        let src = CGEventSource(stateID: .combinedSessionState)
        let vDown = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        vDown?.flags = .maskCommand
        let vUp = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        vUp?.flags = .maskCommand
        vDown?.post(tap: .cghidEventTap)
        vUp?.post(tap: .cghidEventTap)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if pb.changeCount == savedChangeCount, let savedString {
                pb.clearContents()
                pb.setString(savedString, forType: .string)
            }
        }
    }

    private func showCommittedHint(_ text: String) {
        updateState(.committedHint(message: text))
        scheduleHintDismiss(after: 2.0)
    }

    private func scheduleHintDismiss(after seconds: TimeInterval) {
        hintDismissTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                switch self.state {
                case .committedHint, .permissionRequired, .error:
                    self.updateState(.idle)
                default:
                    break
                }
            }
        }
        hintDismissTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func updateState(_ newState: VoiceState) {
        state = newState
        let caret = canUseIMKClient(activeClient) ? InputController.caretRect(activeClient) : .null
        VoiceHUDWindowController.shared.render(state: newState, caretRect: caret)
    }
}
