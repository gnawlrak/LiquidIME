import AVFoundation
import CoreAudio
import Foundation
import IMECore
import Speech

/// 本地音频采集与 RMS 音量/静音监测引擎。
/// - 按键瞬间同步调用 `startImmediateCapture` 开始录进内存环形缓冲，彻底消除异步准备阶段吞首字。
/// - `SpeechAnalyzer` 就绪后通过 `attachAnalyzerSink` 动态挂载并回放已录制的前段缓冲（最多 2.0s）。
/// - 蓝牙耳机连接时默认优先切换至本机宽频 48kHz 麦克风阵列（避免 HFP 窄带低音质与耳机掉到通话模式）。
/// - 导出前使用自适应底噪门限（15 分位帧 RMS）做首尾静音裁剪（保留 0.22s 安全余量）与轻度峰值归一化。
final class AudioCaptureEngine {
    static var hasMicrophonePermission: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func ensureMicrophonePermission() async -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { cont in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    cont.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private var engine: AVAudioEngine?
    private let sinkLock = NSLock()
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var sinkTargetFormat: AVAudioFormat?
    private var captureInputFormat: AVAudioFormat?

    private let recordLock = NSLock()
    private var recordedFloats: [Float] = []
    private var recordedSampleRate: Double = 16_000
    private let maxRecordSeconds: Double = 180

    private var lastLevelReportAt: TimeInterval = 0
    private var lastSpeechAt: TimeInterval = 0
    private var onLevelCallback: (@Sendable (Float) -> Void)?
    private var onSilenceElapsed: (@Sendable (TimeInterval) -> Void)?
    private(set) var isCapturing = false

    /// 零延迟同步启动麦克风采集（不等待 SpeechAnalyzer / AssetInventory / 预热）。
    func startImmediateCapture(
        onLevel: (@Sendable (Float) -> Void)? = nil,
        onSilenceElapsed: (@Sendable (TimeInterval) -> Void)? = nil
    ) throws {
        stop()
        clearRecording()

        let engine = AVAudioEngine()
        self.engine = engine
        let inputNode = engine.inputNode

        // 若默认输入是蓝牙 HFP 且用户开启优先本机麦，则切到本机宽频麦克风阵列
        if UserPrefs.voicePreferBuiltInMic,
           let transport = Self.defaultInputTransportType(),
           transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE,
           let builtInID = Self.builtInInputDeviceID(),
           let audioUnit = inputNode.audioUnit {
            var devID = builtInID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                NSLog("[AFM] 已自动绕开蓝牙 HFP，使用本机宽频麦克风 (deviceID=%u)", builtInID)
            } else {
                NSLog("[AFM] 切换本机麦克风失败 status=%d，回退默认输入", status)
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "LiquidVoice", code: -1, userInfo: [NSLocalizedDescriptionKey: "未检测到可用麦克风输入"])
        }

        recordLock.lock()
        recordedSampleRate = inputFormat.sampleRate
        recordLock.unlock()

        sinkLock.lock()
        captureInputFormat = inputFormat
        continuation = nil
        converter = nil
        sinkTargetFormat = nil
        onLevelCallback = onLevel
        self.onSilenceElapsed = onSilenceElapsed
        sinkLock.unlock()

        let now = ProcessInfo.processInfo.systemUptime
        self.lastSpeechAt = now
        self.lastLevelReportAt = 0

        let maxSamples = Int(inputFormat.sampleRate * maxRecordSeconds)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let rms = Self.computeRMS(buffer: buffer)
            let t = ProcessInfo.processInfo.systemUptime

            self.sinkLock.lock()
            let levelCB = self.onLevelCallback
            let silenceCB = self.onSilenceElapsed
            let cont = self.continuation
            let conv = self.converter
            let targetFmt = self.sinkTargetFormat
            self.sinkLock.unlock()

            if rms > 0.020 {
                self.lastSpeechAt = t
            } else if let silenceCB {
                silenceCB(t - self.lastSpeechAt)
            }

            if let levelCB, t - self.lastLevelReportAt >= 0.033 {
                self.lastLevelReportAt = t
                let normalized = min(1.0, max(0.0, rms * 5.0))
                levelCB(normalized)
            }

            // 直接缓存原生采样率 Float32 单声道样本（零分块重采样失真）
            if let channels = buffer.floatChannelData, buffer.frameLength > 0 {
                let frameCount = Int(buffer.frameLength)
                let channelCount = Int(buffer.format.channelCount)
                self.recordLock.lock()
                if self.recordedFloats.count < maxSamples {
                    let allowed = min(frameCount, maxSamples - self.recordedFloats.count)
                    if channelCount == 1 {
                        self.recordedFloats.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: allowed))
                    } else {
                        let inv = 1.0 / Float(channelCount)
                        for i in 0..<allowed {
                            var sum: Float = 0
                            for ch in 0..<channelCount { sum += channels[ch][i] }
                            self.recordedFloats.append(sum * inv)
                        }
                    }
                }
                self.recordLock.unlock()
            }

            if let cont {
                if let conv, let targetFmt {
                    if let converted = Self.convert(buffer: buffer, using: conv, to: targetFmt) {
                        cont.yield(AnalyzerInput(buffer: converted))
                    }
                } else {
                    cont.yield(AnalyzerInput(buffer: buffer))
                }
            }
        }

        engine.prepare()
        try engine.start()
        isCapturing = true
    }

    /// 兼容旧调用：同步开麦并立刻挂载 `SpeechAnalyzer` 流。
    func start(
        targetFormat: AVAudioFormat?,
        onLevel: @escaping @Sendable (Float) -> Void,
        onSilenceElapsed: (@Sendable (TimeInterval) -> Void)? = nil
    ) throws -> AsyncStream<AnalyzerInput> {
        try startImmediateCapture(onLevel: onLevel, onSilenceElapsed: onSilenceElapsed)
        return attachAnalyzerSink(targetFormat: targetFormat)
    }

    /// 更新回调（用于预录缓冲转正为正式语音会话）。
    func updateCallbacks(
        onLevel: @escaping @Sendable (Float) -> Void,
        onSilenceElapsed: (@Sendable (TimeInterval) -> Void)? = nil
    ) {
        sinkLock.lock()
        onLevelCallback = onLevel
        self.onSilenceElapsed = onSilenceElapsed
        sinkLock.unlock()
        lastSpeechAt = ProcessInfo.processInfo.systemUptime
    }

    /// 将 `SpeechAnalyzer` 流动态挂载到已运行的采集引擎，并回放最近最多 2.0s 的早期音频，防止首字丢失。
    func attachAnalyzerSink(targetFormat: AVAudioFormat?) -> AsyncStream<AnalyzerInput> {
        sinkLock.lock()
        let inputFmt = captureInputFormat
        sinkLock.unlock()

        let conv: AVAudioConverter?
        if let targetFormat, let inputFmt, targetFormat != inputFmt {
            conv = AVAudioConverter(from: inputFmt, to: targetFormat)
        } else {
            conv = nil
        }

        let stream = AsyncStream<AnalyzerInput> { cont in
            // 回放已录缓冲（最多 2.0s），保证 AppleSpeechAnalyzerBackend 同样拿到开头音节
            if let inputFmt {
                self.recordLock.lock()
                let sr = self.recordedSampleRate
                let maxReplay = Int(sr * 2.0)
                let slice: [Float]
                if self.recordedFloats.count > maxReplay {
                    slice = Array(self.recordedFloats.suffix(maxReplay))
                } else {
                    slice = self.recordedFloats
                }
                self.recordLock.unlock()

                if !slice.isEmpty,
                   let monoFmt = AVAudioFormat(standardFormatWithSampleRate: inputFmt.sampleRate, channels: 1),
                   let replayBuf = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: AVAudioFrameCount(slice.count)),
                   let dst = replayBuf.floatChannelData?[0] {
                    replayBuf.frameLength = AVAudioFrameCount(slice.count)
                    slice.withUnsafeBufferPointer { src in
                        if let base = src.baseAddress {
                            dst.update(from: base, count: slice.count)
                        }
                    }
                    if let targetFormat, targetFormat != monoFmt,
                       let replayConv = AVAudioConverter(from: monoFmt, to: targetFormat),
                       let converted = Self.convert(buffer: replayBuf, using: replayConv, to: targetFormat) {
                        cont.yield(AnalyzerInput(buffer: converted))
                    } else if targetFormat == nil || targetFormat == monoFmt {
                        cont.yield(AnalyzerInput(buffer: replayBuf))
                    }
                }
            }

            self.sinkLock.lock()
            self.converter = conv
            self.sinkTargetFormat = targetFormat
            self.continuation = cont
            self.sinkLock.unlock()
        }
        return stream
    }

    func resetSilenceTimer() {
        lastSpeechAt = ProcessInfo.processInfo.systemUptime
    }

    func clearRecording() {
        recordLock.lock()
        recordedFloats.removeAll(keepingCapacity: false)
        recordLock.unlock()
    }

    /// 导出原生采样率单声道 16-bit PCM WAV（自适应底噪门限首尾裁剪 + 轻度音量归一化），交由 Qwen3-ASR 单次高质量重采样。
    func exportRecordedWAV() -> (url: URL, durationSeconds: Double)? {
        recordLock.lock()
        let raw = recordedFloats
        let sr = recordedSampleRate
        recordLock.unlock()
        guard sr > 0, Double(raw.count) / sr >= 0.15 else { return nil }

        // 1. 计算 20ms 帧 RMS 与自适应底噪（15 分位）
        let frameLen = max(1, Int(sr * 0.02))
        let hopLen = max(1, Int(sr * 0.01))
        let trimmed: [Float]
        if raw.count >= frameLen * 2 {
            var frameRMS: [Float] = []
            frameRMS.reserveCapacity(1 + (raw.count - frameLen) / hopLen)
            var start = 0
            while start + frameLen <= raw.count {
                var sum: Float = 0
                for i in start..<(start + frameLen) {
                    let s = raw[i]
                    sum += s * s
                }
                frameRMS.append(sqrtf(sum / Float(frameLen)))
                start += hopLen
            }
            let sorted = frameRMS.sorted()
            let floorIdx = min(sorted.count - 1, Int(Double(sorted.count) * 0.15))
            let noiseFloor = sorted[floorIdx]
            let speechThresh = max(0.0015, noiseFloor * 2.5)

            var firstActive = 0
            while firstActive < frameRMS.count && frameRMS[firstActive] < speechThresh { firstActive += 1 }
            var lastActive = frameRMS.count - 1
            while lastActive > firstActive && frameRMS[lastActive] < speechThresh { lastActive -= 1 }

            let pad = Int(sr * 0.22)
            if firstActive <= lastActive && frameRMS[firstActive] >= speechThresh {
                let sIdx = max(0, firstActive * hopLen - pad)
                let eIdx = min(raw.count, lastActive * hopLen + frameLen + pad)
                trimmed = eIdx > sIdx ? Array(raw[sIdx..<eIdx]) : raw
            } else {
                // 全程轻声时保留原音频，交由服务端 VAD 进一步判定，避免误切
                trimmed = raw
            }
        } else {
            trimmed = raw
        }
        guard Double(trimmed.count) / sr >= 0.12 else { return nil }

        // 2. 轻度峰值归一化（仅在声音偏轻时增益，上限 3.0x，不放大底噪）
        var peak: Float = 0
        for s in trimmed {
            let a = abs(s)
            if a > peak { peak = a }
        }
        let gain: Float = (peak > 0.01 && peak < 0.35) ? min(3.0, 0.7 / peak) : 1.0

        var pcm16 = [Int16](repeating: 0, count: trimmed.count)
        for i in trimmed.indices {
            let scaled = max(-1.0, min(1.0, trimmed[i] * gain))
            pcm16[i] = Int16(scaled * 32767.0)
        }

        let sampleRate = UInt32(sr.rounded())
        let dataSize = UInt32(pcm16.count * MemoryLayout<Int16>.size)
        var wav = Data(capacity: Int(dataSize) + 44)
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { wav.append(contentsOf: $0) }
        }
        wav.append(contentsOf: "RIFF".utf8)
        appendLE(UInt32(36) &+ dataSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))             // PCM chunk size
        appendLE(UInt16(1))              // AudioFormat = PCM
        appendLE(UInt16(1))              // Channels = 1
        appendLE(sampleRate)             // Native sample rate (48000 / 44100 / 16000)
        appendLE(sampleRate &* 2)        // ByteRate = sampleRate * 1 * 2
        appendLE(UInt16(2))              // BlockAlign = 1 * 2
        appendLE(UInt16(16))             // BitsPerSample = 16
        wav.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        pcm16.withUnsafeBufferPointer { ptr in
            wav.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(ptr.baseAddress!).assumingMemoryBound(to: UInt8.self),
                count: Int(dataSize)
            ))
        }

        let url = URL(fileURLWithPath: "/tmp/liquid-voice-\(UUID().uuidString).wav")
        do {
            try wav.write(to: url, options: .atomic)
            return (url, Double(pcm16.count) / sr)
        } catch {
            return nil
        }
    }

    func stop() {
        if let engine = self.engine {
            if isCapturing {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.stop()
            engine.reset()
            self.engine = nil
        }
        isCapturing = false
        sinkLock.lock()
        let cont = continuation
        continuation = nil
        converter = nil
        sinkTargetFormat = nil
        captureInputFormat = nil
        onLevelCallback = nil
        onSilenceElapsed = nil
        sinkLock.unlock()
        cont?.finish()
    }

    // MARK: - CoreAudio 设备选择

    private static func defaultInputTransportType() -> UInt32? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != 0 else {
            return nil
        }
        return transportType(for: deviceID)
    }

    private static func transportType(for deviceID: AudioDeviceID) -> UInt32? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport) == noErr else {
            return nil
        }
        return transport
    }

    private static func builtInInputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr else {
            return nil
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &devices) == noErr else {
            return nil
        }
        for id in devices {
            guard transportType(for: id) == kAudioDeviceTransportTypeBuiltIn else { continue }
            if hasInputChannels(deviceID: id) {
                return id
            }
        }
        return nil
    }

    private static func hasInputChannels(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, rawPtr) == noErr else {
            return false
        }
        let listPtr = rawPtr.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    // MARK: - 音频工具

    private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameCount {
            let s = channelData[i]
            sum += s * s
        }
        return sqrtf(sum / Float(frameCount))
    }

    private static func convert(
        buffer: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var error: NSError?
        var consumed = false
        converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        if error != nil || outBuffer.frameLength == 0 { return nil }
        return outBuffer
    }
}
