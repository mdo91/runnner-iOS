import Foundation
import Security

extension Notification.Name {
  static let runnerAuthenticationInvalidated = Notification.Name("runner.authenticationInvalidated")
  static let runnerAccountDeletionWillBegin = Notification.Name("runner.accountDeletionWillBegin")
}

/// Firebase persists credentials. Only Apple's stable provider identifier is stored here.
enum AppleSessionIdentifier {
  private static var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.run.mdo.analyze.track.apple-session",
     kSecAttrAccount as String: "apple-user-id"]
  }
  static func load() -> String? {
    var lookup = query
    lookup[kSecReturnData as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    guard SecItemCopyMatching(lookup as CFDictionary, &value) == errSecSuccess,
      let data = value as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
  static func save(_ identifier: String) {
    var item = query
    item[kSecValueData as String] = Data(identifier.utf8)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    if SecItemAdd(item as CFDictionary, nil) == errSecDuplicateItem {
      SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(identifier.utf8)] as CFDictionary)
    }
  }
  static func clear() { SecItemDelete(query as CFDictionary) }
}
