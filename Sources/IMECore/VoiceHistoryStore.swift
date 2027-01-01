import Foundation

/// 本地最近语音转写历史（最多保留 50 条，受 PrivacyGuard 守卫，防丢与一键重贴）。
public final class VoiceHistoryStore: @unchecked Sendable {
    public static let shared = VoiceHistoryStore()

    private let lock = NSLock()
    private let fileURL: URL
    private let maxEntries = 50
    private var entries: [VoiceHistoryEntry] = []

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Liquid", isDirectory: true)
            self.fileURL = dir.appendingPathComponent("voice-history.json")
        }
        load()
    }

    public var allEntries: [VoiceHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public var latest: VoiceHistoryEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries.first
    }

    public func record(
        rawText: String,
        finalText: String,
        mode: VoiceMode,
        engineName: String,
        polishEngineName: String,
        hostBundleID: String?
    ) {
        let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFinal.isEmpty else { return }
        guard PrivacyGuard.allowsPersonalLearning(hostBundleID: hostBundleID) else { return }

        let entry = VoiceHistoryEntry(
            rawText: rawText,
            finalText: trimmedFinal,
            modeRaw: mode.rawValue,
            engineName: engineName,
            polishEngineName: polishEngineName
        )
        lock.lock()
        entries.insert(entry, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        let snapshot = entries
        lock.unlock()
        save(snapshot)
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        save([])
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([VoiceHistoryEntry].self, from: data) else {
            return
        }
        lock.lock()
        entries = Array(decoded.prefix(maxEntries))
        lock.unlock()
    }

    private func save(_ snapshot: [VoiceHistoryEntry]) {
        let url = fileURL
        DispatchQueue.global(qos: .utility).async {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
