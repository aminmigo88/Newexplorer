import Foundation
import Security

// One place that keeps secrets in the iPhone's Keychain, for this device only and only while it's unlocked.
// Each kind of server has its own service name; the names are unchanged so saved passwords keep working.
struct KeychainStore: Sendable {
    let service: String

    static let windowsShares = KeychainStore(service: "Newexplorer.WindowsShare")
    static let sftp = KeychainStore(service: "Newexplorer.SFTP")
    static let webDAV = KeychainStore(service: "Newexplorer.WebDAV")

    // The search keys for one secret; internal so tests can check them without a Keychain.
    func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    @discardableResult
    func set(_ secret: String, account: String) -> Bool {
        SecItemDelete(item(account) as CFDictionary)
        var added = item(account)
        added[kSecValueData as String] = Data(secret.utf8)
        added[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(added as CFDictionary, nil) == errSecSuccess
    }
    func get(account: String) -> String? {
        var query = item(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    func remove(account: String) {
        SecItemDelete(item(account) as CFDictionary)
    }
}
