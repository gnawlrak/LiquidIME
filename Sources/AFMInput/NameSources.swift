import Contacts
import Foundation
import IMECore

/// 聚合人名来源：
/// 1. gbrain（仅当 `GbrianSync.isEnabled` 为 true）；
/// 2. 本地自定义词表 `custom-names.txt`（每行一个人名，`#` 开头为注释）；
/// 3. macOS 通讯录（仅在已授权时静默加载，绝不在打字路径主动弹窗）。
final class NameSourceStore {
    static let shared = NameSourceStore()

    private let queue = DispatchQueue(label: "com.gnawlrak.liquid.name-sources", qos: .utility)
    private let lock = NSLock()
    private var localPeople: [GbrianName] = []
    private var loaded = false

    private static var appFolderName: String {
        Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime" ? "LiquidIME" : "Liquid"
    }

    static var customNamesURL: URL {
        if let override = ProcessInfo.processInfo.environment["LIQUID_CUSTOM_NAMES_PATH"] {
            return URL(fileURLWithPath: override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(appFolderName)/custom-names.txt")
    }

    private init() {
        reloadLocalSourcesSync()
    }

    var isAvailable: Bool {
        lock.lock()
        let hasLocal = !localPeople.isEmpty
        lock.unlock()
        return GbrianSync.isEnabled || hasLocal || contactsAuthorized
    }

    var contactsAuthorized: Bool {
        CNContactStore.authorizationStatus(for: .contacts) == .authorized
    }

    var nameCount: Int {
        lock.lock()
        let peopleSnapshot = localPeople
        lock.unlock()
        var seen = Set<String>()
        var count = 0
        if GbrianSync.isEnabled {
            count += GbrianSync.shared.nameCount
        }
        for person in peopleSnapshot where seen.insert(person.display).inserted {
            count += 1
        }
        return count
    }

    func allDisplayNames(limit: Int = 25) -> [String] {
        guard limit > 0 else { return [] }
        lock.lock()
        let peopleSnapshot = localPeople
        lock.unlock()
        var seen = Set<String>()
        var result: [String] = []
        let gbrainNames = GbrianSync.isEnabled ? GbrianSync.shared.cachedDisplayNames : []
        for name in (gbrainNames + peopleSnapshot.map(\.display)) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
                if result.count >= limit { break }
            }
        }
        return result
    }

    func refreshIfNeeded() {
        if GbrianSync.isEnabled {
            GbrianSync.shared.refreshNamesIfNeeded()
        }
        lock.lock()
        let alreadyLoaded = loaded
        lock.unlock()
        if !alreadyLoaded {
            reload()
        }
    }

    func reload(completion: ((Int) -> Void)? = nil) {
        if GbrianSync.isEnabled {
            GbrianSync.shared.refreshNames(force: true)
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.reloadLocalSourcesSync()
            let total = self.nameCount
            DispatchQueue.main.async { completion?(total) }
        }
    }

    func requestContactsAccess(completion: @escaping (Bool) -> Void) {
        let store = CNContactStore()
        store.requestAccess(for: .contacts) { [weak self] granted, _ in
            if granted {
                self?.reload { _ in
                    completion(true)
                }
            } else {
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    func ensureCustomNamesFileExists() -> URL {
        let url = Self.customNamesURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let template = "# LiquidIME 自定义人名词表（每行一个名字，# 开头为注释）\n# 示例：\n# 张三\n# 李四\n"
            try? template.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    func nameMatches(for preedit: String, limit: Int = 4) -> [GbrianNameMatch] {
        lock.lock()
        let peopleSnapshot = localPeople
        lock.unlock()
        var combined: [GbrianNameMatch] = []
        if GbrianSync.isEnabled {
            combined.append(contentsOf: GbrianSync.shared.nameMatches(for: preedit, limit: limit))
        }
        if !peopleSnapshot.isEmpty {
            combined.append(contentsOf: GbrianSync.matchNames(preedit: preedit, people: peopleSnapshot, limit: limit))
        }
        var bestByDisplay: [String: GbrianNameMatch] = [:]
        for item in combined {
            if let existing = bestByDisplay[item.display], existing.score >= item.score {
                continue
            }
            bestByDisplay[item.display] = item
        }
        return bestByDisplay.values
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.display.count < rhs.display.count
            }
            .prefix(limit)
            .map { $0 }
    }

    private func reloadLocalSourcesSync() {
        var entries: [GbrianName] = []
        var seen = Set<String>()

        if let text = try? String(contentsOf: Self.customNamesURL, encoding: .utf8) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#"),
                      let entry = GbrianSync.buildNameEntry(display: line),
                      seen.insert(entry.display).inserted else { continue }
                entries.append(entry)
            }
        }

        if ProcessInfo.processInfo.environment["LIQUID_SKIP_CONTACTS"] != "1",
           CNContactStore.authorizationStatus(for: .contacts) == .authorized {
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactNicknameKey as CNKeyDescriptor,
            ]
            let request = CNContactFetchRequest(keysToFetch: keys)
            try? store.enumerateContacts(with: request) { contact, _ in
                let full = (contact.familyName + contact.givenName)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                for candidate in [full, contact.nickname.trimmingCharacters(in: .whitespacesAndNewlines)] {
                    guard !candidate.isEmpty,
                          let entry = GbrianSync.buildNameEntry(display: candidate),
                          seen.insert(entry.display).inserted else { continue }
                    entries.append(entry)
                }
            }
        }

        lock.lock()
        localPeople = entries
        loaded = true
        lock.unlock()
    }
}
