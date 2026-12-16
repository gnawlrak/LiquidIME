import Foundation
import IMECore

protocol HabitSyncBackend {
    var id: String { get }
    var displayName: String { get }
    var isAvailable: Bool { get }
    func pull() -> PersonalRanking.SyncState?
    @discardableResult
    func push(_ state: PersonalRanking.SyncState) -> Bool
}

final class ICloudDriveSyncBackend: HabitSyncBackend {
    private struct Payload: Codable {
        let version: Int
        let updatedAt: String
        let counts: [String: Int]
        let lastChoices: [String: String]?
        let phrases: [String: String]?
    }

    let id = "icloud"
    let displayName = "iCloud Drive"
    let fileURL: URL

    init(directory: URL? = nil) {
        let base = directory ?? Self.defaultDirectory()
        self.fileURL = base.appendingPathComponent("habits.json")
    }

    var isAvailable: Bool {
        if ProcessInfo.processInfo.environment["LIQUID_ICLOUD_SYNC_DIR"] != nil {
            return true
        }
        let mobileDocs = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        return FileManager.default.fileExists(atPath: mobileDocs.path)
    }

    private static func defaultDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_ICLOUD_SYNC_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let folder = Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime"
            ? "LiquidIME" : "Liquid"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs/\(folder)", isDirectory: true)
    }

    func pull() -> PersonalRanking.SyncState? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        return PersonalRanking.SyncState(
            counts: payload.counts,
            lastChoices: payload.lastChoices ?? [:],
            phrases: payload.phrases ?? [:]
        )
    }

    @discardableResult
    func push(_ state: PersonalRanking.SyncState) -> Bool {
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let remote = pull() ?? PersonalRanking.SyncState()
            let merged = Self.merge(local: state, remote: remote)
            let payload = Payload(
                version: 2,
                updatedAt: ISO8601DateFormatter().string(from: Date()),
                counts: merged.counts,
                lastChoices: merged.lastChoices.isEmpty ? nil : merged.lastChoices,
                phrases: merged.phrases.isEmpty ? nil : merged.phrases
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            DebugLog.error("iCloud 习惯同步失败: \(error.localizedDescription)")
            return false
        }
    }

    static func merge(
        local: PersonalRanking.SyncState,
        remote: PersonalRanking.SyncState
    ) -> PersonalRanking.SyncState {
        var counts = remote.counts
        for (key, value) in local.counts {
            counts[key] = max(counts[key] ?? 0, min(99, max(0, value)))
        }
        var lastChoices = remote.lastChoices
        for (input, choice) in local.lastChoices {
            lastChoices[input] = choice
        }
        var phrases = remote.phrases
        for (key, phrase) in local.phrases {
            phrases[key] = phrase
        }
        return PersonalRanking.SyncState(counts: counts, lastChoices: lastChoices, phrases: phrases)
    }
}

final class HabitSyncManager {
    static let shared = HabitSyncManager()

    private let queue = DispatchQueue(label: "com.gnawlrak.liquid.habit-sync", qos: .utility)
    private let icloud = ICloudDriveSyncBackend()
    private var started = false
    private var pushTimer: DispatchSourceTimer?
    private var refreshTimer: DispatchSourceTimer?

    private init() {}

    var activeBackendID: String {
        let configured = UserPrefs.syncBackendID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch configured {
        case "none":
            return "none"
        case "icloud":
            return "icloud"
        case "gbrain":
            return GbrianSync.isEnabled ? "gbrain" : "none"
        default:
            return GbrianSync.isEnabled ? "gbrain" : "none"
        }
    }

    var isICloudAvailable: Bool { icloud.isAvailable }

    func start() {
        switch activeBackendID {
        case "gbrain":
            GbrianSync.shared.start()
        case "icloud":
            guard !started else { return }
            started = true
            syncNow()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 300, repeating: 300, leeway: .seconds(30))
            timer.setEventHandler { [weak self] in self?.triggerICloudSync() }
            timer.resume()
            refreshTimer = timer
        default:
            break
        }
    }

    func pullHabitsIfNeeded() {
        switch activeBackendID {
        case "gbrain":
            GbrianSync.shared.pullHabitsIfNeeded()
        case "icloud":
            queue.async { [weak self] in self?.pullICloudOnly() }
        default:
            break
        }
    }

    func recordSelection(input: String, candidate: String) {
        switch activeBackendID {
        case "gbrain":
            GbrianSync.shared.recordSelection(input: input, candidate: candidate)
        case "icloud":
            queue.async { [weak self] in
                guard let self else { return }
                self.pushTimer?.cancel()
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + 3)
                timer.setEventHandler { [weak self] in self?.triggerICloudSync() }
                timer.resume()
                self.pushTimer = timer
            }
        default:
            break
        }
    }

    func syncNow(completion: ((String) -> Void)? = nil) {
        switch activeBackendID {
        case "gbrain":
            GbrianSync.shared.start()
            GbrianSync.shared.pullHabitsIfNeeded()
            completion?("已触发 gbrain 同步。")
        case "icloud":
            triggerICloudSync(completion: completion)
        default:
            completion?("当前未启用同步后端。")
        }
    }

    private func pullICloudOnly() {
        guard icloud.isAvailable, let remote = icloud.pull(), !remote.isEmpty else { return }
        DispatchQueue.main.async {
            _ = PersonalRanking.shared.merge(remote)
        }
    }

    private func triggerICloudSync(completion: ((String) -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let local = PersonalRanking.shared.syncState
            self.queue.async { [weak self] in
                guard let self else { return }
                let ok = self.syncICloudNow(local: local)
                let msg = ok ? "iCloud Drive 同步完成。" : "iCloud Drive 不可用或写入失败。"
                DispatchQueue.main.async { completion?(msg) }
            }
        }
    }

    @discardableResult
    private func syncICloudNow(local: PersonalRanking.SyncState) -> Bool {
        guard icloud.isAvailable else { return false }
        if let remote = icloud.pull(), !remote.isEmpty {
            DispatchQueue.main.async {
                _ = PersonalRanking.shared.merge(remote)
            }
        }
        return icloud.push(local)
    }
}
