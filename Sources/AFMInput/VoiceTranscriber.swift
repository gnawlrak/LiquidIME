import AVFoundation
import Foundation
import IMECore
import Speech

/// 端侧语音识别后端抽象协议（方便未来扩展本地 whisper.cpp / SenseVoice）。
protocol VoiceASRBackend: AnyObject {
    func start(
        locale: Locale,
        contextualStrings: [String],
        capture: AudioCaptureEngine,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinalSegment: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onSilence: @escaping @MainActor (TimeInterval) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws
    func finishAndCollectFinal(stopCapture: Bool) async -> String
    func cancel(stopCapture: Bool) async
}

/// 基于 macOS 26 原生 `SpeechAnalyzer` + `DictationTranscriber` 的全本地流式转写后端。
final class AppleSpeechAnalyzerBackend: VoiceASRBackend {
    private var analyzer: SpeechAnalyzer?
    private var transcriber: DictationTranscriber?
    private var capture: AudioCaptureEngine?
    private var resultTask: Task<Void, Never>?
    private var analyzeTask: Task<Void, Never>?
    private var finalizedParts: [String] = []
    private var latestVolatile: String = ""

    static func installedLocales() async -> [String] {
        await DictationTranscriber.installedLocales.map(\.identifier).sorted()
    }

    static func isLocaleInstalled(_ identifier: String) async -> Bool {
        let target = Locale(identifier: identifier)
        let installed = await DictationTranscriber.installedLocales
        return installed.contains {
            $0.language.languageCode == target.language.languageCode
                && ($0.region == target.region || target.region == nil)
        }
    }

    static func ensureLocaleInstalled(_ identifier: String) async throws -> Bool {
        if await isLocaleInstalled(identifier) { return true }
        let transcriber = DictationTranscriber(locale: Locale(identifier: identifier), preset: .progressiveLongDictation)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        return await isLocaleInstalled(identifier)
    }

    func start(
        locale: Locale,
        contextualStrings: [String],
        capture: AudioCaptureEngine,
        onPartial: @escaping @MainActor (String) -> Void,
        onFinalSegment: @escaping @MainActor (String) -> Void,
        onLevel: @escaping @MainActor (Float) -> Void,
        onSilence: @escaping @MainActor (TimeInterval) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) async throws {
        await cancel(stopCapture: false)
        self.capture = capture
        self.finalizedParts = []
        self.latestVolatile = ""

        let transcriber = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        self.transcriber = transcriber

        // 若本地尚未安装该语种资产，尝试触发系统静默下载
        let installed = await Self.isLocaleInstalled(locale.identifier)
        if !installed, let request = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let context = AnalysisContext()
        if !contextualStrings.isEmpty {
            context.contextualStrings[.general] = Array(contextualStrings.prefix(80))
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.setContext(context)
        let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        try await analyzer.prepareToAnalyze(in: targetFormat)
        self.analyzer = analyzer

        let inputStream: AsyncStream<AnalyzerInput>
        if capture.isCapturing {
            capture.updateCallbacks(
                onLevel: { level in
                    Task { @MainActor in onLevel(level) }
                },
                onSilenceElapsed: { seconds in
                    Task { @MainActor in onSilence(seconds) }
                }
            )
            inputStream = capture.attachAnalyzerSink(targetFormat: targetFormat)
        } else {
            inputStream = try capture.start(
                targetFormat: targetFormat,
                onLevel: { level in
                    Task { @MainActor in onLevel(level) }
                },
                onSilenceElapsed: { seconds in
                    Task { @MainActor in onSilence(seconds) }
                }
            )
        }

        resultTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, !Task.isCancelled else { break }
                    let piece = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        if !piece.isEmpty {
                            self.finalizedParts.append(piece)
                            self.latestVolatile = ""
                            let merged = self.mergedText()
                            await MainActor.run { onFinalSegment(merged) }
                        }
                    } else {
                        self.latestVolatile = piece
                        let merged = self.mergedText()
                        await MainActor.run { onPartial(merged) }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { onError(error) }
                }
            }
        }

        analyzeTask = Task {
            do {
                try await analyzer.start(inputSequence: inputStream)
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { onError(error) }
                }
            }
        }
    }

    func finishAndCollectFinal(stopCapture: Bool = true) async -> String {
        if stopCapture { capture?.stop() }
        if let analyzer {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        // 等待结果流自然排空（最多 1.2s，防止吞尾字）
        let taskToWait = resultTask
        await withTaskGroup(of: Void.self) { group in
            if let taskToWait {
                group.addTask {
                    _ = await taskToWait.value
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            _ = await group.next()
            group.cancelAll()
        }
        resultTask?.cancel()
        analyzeTask?.cancel()
        resultTask = nil
        analyzeTask = nil
        analyzer = nil
        transcriber = nil
        capture = nil
        return mergedText()
    }

    func cancel(stopCapture: Bool = true) async {
        if stopCapture { capture?.stop() }
        resultTask?.cancel()
        analyzeTask?.cancel()
        if let analyzer {
            await analyzer.cancelAndFinishNow()
        }
        resultTask = nil
        analyzeTask = nil
        analyzer = nil
        transcriber = nil
        capture = nil
        finalizedParts.removeAll()
        latestVolatile = ""
    }

    func consumeCurrentTranscriptSnapshot() -> String {
        let current = mergedText()
        finalizedParts.removeAll()
        latestVolatile = ""
        return current
    }

    private func mergedText() -> String {
        var combined = finalizedParts.joined(separator: "")
        if !latestVolatile.isEmpty {
            combined += latestVolatile
        }
        return combined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 对本地音频文件运行端到端 `SpeechAnalyzer` 转写（用于 `--voice-selftest` 无物理麦克风闭环测试）。
    static func transcribeAudioFile(
        url: URL,
        locale: Locale = Locale(identifier: "zh-CN"),
        contextualStrings: [String] = []
    ) async throws -> String {
        let transcriber = DictationTranscriber(locale: locale, preset: .longDictation)
        let context = AnalysisContext()
        if !contextualStrings.isEmpty {
            context.contextualStrings[.general] = Array(contextualStrings.prefix(80))
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        try await analyzer.setContext(context)
        let audioFile = try AVAudioFile(forReading: url)

        var finals: [String] = []
        var volatile = ""
        let collector = Task {
            for try await result in transcriber.results {
                let text = String(result.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if result.isFinal {
                    if !text.isEmpty { finals.append(text) }
                    volatile = ""
                } else {
                    volatile = text
                }
            }
        }
        try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
        _ = try? await collector.value
        let combined = (finals.joined(separator: "") + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
        return combined
    }
}
