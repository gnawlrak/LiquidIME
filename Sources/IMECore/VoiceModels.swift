import Foundation

/// 语音处理模式。
public enum VoiceMode: String, CaseIterable, Codable, Sendable {
    case polish
    case structured
    case raw
    case translateEN
    case translateZH
    case concise

    public var displayName: String {
        switch self {
        case .polish: return "智能润色"
        case .structured: return "结构化排版"
        case .raw: return "原文直出"
        case .translateEN: return "语音译英"
        case .translateZH: return "语音译中"
        case .concise: return "精简要点"
        }
    }

    public var badgeText: String {
        switch self {
        case .polish: return "✦ 润色"
        case .structured: return "✦ 结构"
        case .raw: return "原文"
        case .translateEN: return "译英"
        case .translateZH: return "译中"
        case .concise: return "精简"
        }
    }

    public func next() -> VoiceMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .polish }
        return all[(idx + 1) % all.count]
    }
}

/// 语音触发方式。
public enum VoiceTriggerMode: String, CaseIterable, Codable, Sendable {
    case f5AndRightOption
    case f5Tap
    case rightOptionHold
    case optionSpace

    public var displayName: String {
        switch self {
        case .f5AndRightOption: return "短按 F5（保留长按 Siri）+ 长按右 Option"
        case .f5Tap: return "仅短按 F5（保留长按 Siri）"
        case .rightOptionHold: return "仅长按右 Option"
        case .optionSpace: return "仅 ⌥Space 切换"
        }
    }

    public var usesF5: Bool {
        self == .f5AndRightOption || self == .f5Tap
    }

    public var usesRightOption: Bool {
        self == .f5AndRightOption || self == .rightOptionHold
    }
}

/// 语音上屏方式（A: 悬浮胶囊自动上屏，B: 光标处实时内联原地重排，均可在设置里自由切换）。
public enum VoiceInputStyle: String, CaseIterable, Codable, Sendable {
    case floatingAutoInsert
    case inlineRealtime

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        switch raw {
        case "floatingAutoInsert", "floatingPreview":
            self = .floatingAutoInsert
        case "inlineRealtime":
            self = .inlineRealtime
        default:
            self = .floatingAutoInsert
        }
    }

    public static func fromStored(_ raw: String?) -> VoiceInputStyle {
        switch raw {
        case "inlineRealtime":
            return .inlineRealtime
        case "floatingAutoInsert", "floatingPreview":
            return .floatingAutoInsert
        default:
            return .floatingAutoInsert
        }
    }

    public var displayName: String {
        switch self {
        case .floatingAutoInsert: return "悬浮胶囊实时预览，松手自动上屏（推荐 · 全应用通用）"
        case .inlineRealtime: return "光标处实时内联，结束原地重排"
        }
    }
}

/// 本地语音润色后端选择。
public enum VoicePolishEngine: String, CaseIterable, Codable, Sendable {
    case auto
    case localMLX
    case localOpenAI
    case appleAFM3

    public var displayName: String {
        switch self {
        case .auto: return "自动优先（本地 MLX → Ollama → AFM3）"
        case .localMLX: return "本地 MLX 大模型（Qwen3-4B / Qwen2.5-7B）"
        case .localOpenAI: return "本地 Ollama / OpenAI 兼容端点"
        case .appleAFM3: return "macOS 内置 AFM3（零下载）"
        }
    }
}

/// 语气正式度。
public enum VoiceToneLevel: String, CaseIterable, Codable, Sendable {
    case casual
    case balanced
    case formal

    public var displayName: String {
        switch self {
        case .casual: return "口语自然"
        case .balanced: return "清晰均衡"
        case .formal: return "书面正式"
        }
    }
}

/// 分场景/按应用语音排版与语气规则。
public struct VoiceStyleRules: Codable, Equatable, Sendable {
    public var tone: VoiceToneLevel
    public var stripTrailingPeriod: Bool
    public var cjkLatinSpacing: Bool
    public var autoListFormatting: Bool
    public var customInstruction: String

    public init(
        tone: VoiceToneLevel = .balanced,
        stripTrailingPeriod: Bool = false,
        cjkLatinSpacing: Bool = true,
        autoListFormatting: Bool = true,
        customInstruction: String = ""
    ) {
        self.tone = tone
        self.stripTrailingPeriod = stripTrailingPeriod
        self.cjkLatinSpacing = cjkLatinSpacing
        self.autoListFormatting = autoListFormatting
        self.customInstruction = customInstruction
    }

    private enum CodingKeys: String, CodingKey {
        case tone, stripTrailingPeriod, cjkLatinSpacing, autoListFormatting, customInstruction
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tone = try c.decodeIfPresent(VoiceToneLevel.self, forKey: .tone) ?? .balanced
        stripTrailingPeriod = try c.decodeIfPresent(Bool.self, forKey: .stripTrailingPeriod) ?? false
        cjkLatinSpacing = try c.decodeIfPresent(Bool.self, forKey: .cjkLatinSpacing) ?? true
        autoListFormatting = try c.decodeIfPresent(Bool.self, forKey: .autoListFormatting) ?? true
        customInstruction = try c.decodeIfPresent(String.self, forKey: .customInstruction) ?? ""
    }
}

/// 一键个性化表达风格预设。
public enum VoiceStylePreset: String, CaseIterable, Sendable {
    case casualChat
    case crispWork
    case structuredDoc
    case ultraFaithful

    public var displayName: String {
        switch self {
        case .casualChat: return "自然聊天"
        case .crispWork: return "极简干练"
        case .structuredDoc: return "结构清晰"
        case .ultraFaithful: return "原汁原味"
        }
    }

    public var rules: VoiceStyleRules {
        switch self {
        case .casualChat:
            return VoiceStyleRules(tone: .casual, stripTrailingPeriod: true, cjkLatinSpacing: true, autoListFormatting: false, customInstruction: "保留轻松口吻，少用书面词")
        case .crispWork:
            return VoiceStyleRules(tone: .balanced, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: false, customInstruction: "精炼直接，技术术语保留英文")
        case .structuredDoc:
            return VoiceStyleRules(tone: .balanced, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: true, customInstruction: "条理清晰，分点表达")
        case .ultraFaithful:
            return VoiceStyleRules(tone: .casual, stripTrailingPeriod: false, cjkLatinSpacing: true, autoListFormatting: false, customInstruction: "尽量一字不改，仅删明显口癖与自纠")
        }
    }
}

/// 用户改写对比样本（Layer 2）。
public struct VoiceEditExample: Codable, Equatable, Sendable {
    public let rawText: String
    public let modelOutput: String
    public let userFinal: String
    public let sceneRaw: String
    public let timestamp: Date

    public init(
        rawText: String,
        modelOutput: String,
        userFinal: String,
        sceneRaw: String,
        timestamp: Date = Date()
    ) {
        self.rawText = rawText
        self.modelOutput = modelOutput
        self.userFinal = userFinal
        self.sceneRaw = sceneRaw
        self.timestamp = timestamp
    }
}

/// 本地语音历史记录条目（防丢 + 一键重贴）。
public struct VoiceHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let rawText: String
    public let finalText: String
    public let modeRaw: String
    public let engineName: String
    public let polishEngineName: String
    public let timestamp: Date

    public init(
        id: UUID = UUID(),
        rawText: String,
        finalText: String,
        modeRaw: String,
        engineName: String,
        polishEngineName: String = "",
        timestamp: Date = Date()
    ) {
        self.id = id
        self.rawText = rawText
        self.finalText = finalText
        self.modeRaw = modeRaw
        self.engineName = engineName
        self.polishEngineName = polishEngineName
        self.timestamp = timestamp
    }
}

/// 语音状态机共享状态。
public enum VoiceState: Equatable, Sendable {
    case idle
    case listening(level: Float, partial: String, mode: VoiceMode)
    case processing(raw: String, partialOutput: String, mode: VoiceMode)
    case preview(raw: String, processed: String, mode: VoiceMode)
    case committedHint(message: String)
    case permissionRequired(message: String)
    case error(String)
}

/// 语音后处理结果。
public struct VoicePostProcessResult: Equatable, Sendable {
    public let text: String
    public let usedAFM: Bool
    public let timedOut: Bool
    public let fallbackReason: String?
    public let elapsedMs: Int
    public let backendName: String

    public init(
        text: String,
        usedAFM: Bool,
        timedOut: Bool,
        fallbackReason: String? = nil,
        elapsedMs: Int,
        backendName: String = ""
    ) {
        self.text = text
        self.usedAFM = usedAFM
        self.timedOut = timedOut
        self.fallbackReason = fallbackReason
        self.elapsedMs = elapsedMs
        self.backendName = backendName
    }
}

/// 本地语音识别引擎选项。
public enum VoiceASREngine: String, CaseIterable, Codable, Sendable {
    case qwen3ASR1_7B = "mlx-community/Qwen3-ASR-1.7B-8bit"
    case qwen3ASR0_6B = "mlx-community/Qwen3-ASR-0.6B-8bit"
    case appleNative = "apple-speech-analyzer"

    public var displayName: String {
        switch self {
        case .qwen3ASR1_7B: return "Qwen3-ASR 1.7B（本地 MLX · 最高精度）"
        case .qwen3ASR0_6B: return "Qwen3-ASR 0.6B（本地 MLX · 轻量极速）"
        case .appleNative: return "macOS 原生 SpeechAnalyzer"
        }
    }

    public var shortName: String {
        switch self {
        case .qwen3ASR1_7B: return "Qwen3-ASR 1.7B"
        case .qwen3ASR0_6B: return "Qwen3-ASR 0.6B"
        case .appleNative: return "Apple 听写"
        }
    }

    public var isQwen: Bool { self != .appleNative }
}
