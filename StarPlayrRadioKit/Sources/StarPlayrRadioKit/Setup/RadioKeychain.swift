import Foundation
import Security

/// Keychain storage for SiriusXM credentials, session tokens, AES media keys, and cookies.
/// Transparently migrates legacy values from UserDefaults.standard on first read and falls
/// back to process memory when running in unsigned unit-test environments without Keychain access.
public enum RadioKeychain {
    private static let service = "com.doctordurant.xmwatch.radio"
    private static let lock = NSLock()
    private static var memoryFallback: [String: Data] = [:]

    private static var isRunningTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.environment["XM_SKIP_STARTUP_FOR_TESTS"] == "1"
    }

    public static func setString(_ value: String, forKey key: String) {
        setData(Data(value.utf8), forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
    }

    public static func string(forKey key: String) -> String? {
        if let data = data(forKey: key), let value = String(data: data, encoding: .utf8) {
            return value
        }
        // Migrate legacy plaintext value from UserDefaults.standard
        if let legacy = UserDefaults.standard.string(forKey: key), !legacy.isEmpty {
            setString(legacy, forKey: key)
            return legacy
        }
        return nil
    }

    public static func setData(_ value: Data, forKey key: String) {
        lock.withLock { memoryFallback[key] = value }
        guard !isRunningTests else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let update: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess {
            return
        }
        if status != errSecItemNotFound {
            SecItemDelete(query as CFDictionary)
        }
        var add = query
        add[kSecValueData as String] = value
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        _ = SecItemAdd(add as CFDictionary, nil)
    }

    public static func data(forKey key: String) -> Data? {
        if let cached = lock.withLock({ memoryFallback[key] }) {
            return cached
        }
        guard !isRunningTests else { return nil }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        lock.withLock { memoryFallback[key] = data }
        return data
    }

    public static func delete(forKey key: String) {
        lock.withLock { _ = memoryFallback.removeValue(forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        guard !isRunningTests else { return }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }

    public static func deleteAllSecrets() {
        for key in ["pass", "token", "key", "keyurl", "consumer", "siriusxm", "gupid"] {
            delete(forKey: key)
        }
    }
}
