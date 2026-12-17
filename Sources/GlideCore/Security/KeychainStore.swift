import Foundation
import Security

public enum KeychainStore {
    private static let service = "dev.glide.Glide.keys"

    public static func save(key: String, account: String) -> Bool {
        let data = Data(key.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    public static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// Resolves a provider key from Keychain first, then environment variables (never logs values).
    public static func resolveAPIKey(vendor: String) -> String? {
        let normalized = vendor.lowercased()
        if let stored = load(account: normalized), !stored.isEmpty {
            return stored
        }
        let envNames: [String]
        switch normalized {
        case "anthropic": envNames = ["ANTHROPIC_API_KEY"]
        case "openai": envNames = ["OPENAI_API_KEY"]
        case "gemini", "google": envNames = ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        case "openrouter": envNames = ["OPENROUTER_API_KEY"]
        case "groq": envNames = ["GROQ_API_KEY"]
        default: envNames = ["GLIDE_API_KEY", "OPENAI_API_KEY"]
        }
        let env = ProcessInfo.processInfo.environment
        for name in envNames {
            if let val = env[name], !val.isEmpty {
                return val
            }
        }
        return nil
    }
}
