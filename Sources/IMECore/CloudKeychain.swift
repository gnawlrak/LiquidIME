import Foundation
import Security

/// 云端 API Key 存 Keychain，不再明文写 IME defaults。
public enum CloudKeychain {
    private static let service = Bundle.main.bundleIdentifier == "com.gnawlrak.inputmethod.liquidime"
        ? "com.gnawlrak.inputmethod.liquidime.cloud"
        : "com.gnawlrak.inputmethod.liquid.cloud"
    private static let account = "api-key"
    private static let lock = NSLock()
    private static var cached: String?

    public static var apiKey: String {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let string = String(data: data, encoding: .utf8) else {
            lock.lock()
            cached = ""
            lock.unlock()
            return ""
        }
        lock.lock()
        cached = string
        lock.unlock()
        return string
    }

    public static func store(_ value: String) {
        let key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        cached = key
        lock.unlock()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !key.isEmpty, let data = key.data(using: .utf8) else { return }
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}
