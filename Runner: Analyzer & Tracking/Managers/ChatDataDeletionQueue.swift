import Foundation
import Security

/// Persists withdrawals and serializes cleanup per account before any new chat request.
@MainActor final class ChatDataDeletionQueue {
  private let defaults: UserDefaults
  private let key: String
  private var pending: [String: String]
  private var tasks: [String: Task<Void, Error>] = [:]

  init(defaults: UserDefaults, key: String = "runnerChat.pendingDataDeletion") {
    self.defaults = defaults
    self.key = key
    if let saved = defaults.dictionary(forKey: key) as? [String: String] {
      pending = saved
    } else {
      // Migrate the original set-shaped queue without losing an offline withdrawal.
      pending = Dictionary(uniqueKeysWithValues:
        Set(defaults.stringArray(forKey: key) ?? []).map { ($0, UUID().uuidString) })
    }
  }

  func enqueue(uid: String) {
    guard !uid.isEmpty else { return }
    pending[uid] = UUID().uuidString
    persist()
  }

  var pendingIDs: [String] { Array(pending.keys) }

  func hasPending(uid: String) -> Bool { pending[uid] != nil }

  func flush(
    uid: String, deleting: @escaping @MainActor (String) async throws -> Void
  ) async throws {
    if let task = tasks[uid] {
      try await task.value
      return
    }
    guard pending[uid] != nil else { return }
    let task = Task { @MainActor in
      defer { self.tasks[uid] = nil }
      while let ticket = self.pending[uid] {
        try await deleting(uid)
        // Another withdrawal during an in-flight DELETE must also finish before
        // waiters can send fresh content. Never clear its newer persisted ticket.
        if self.pending[uid] == ticket {
          self.pending.removeValue(forKey: uid)
          self.persist()
        }
      }
    }
    tasks[uid] = task
    try await task.value
  }

  private func persist() {
    if pending.isEmpty { defaults.removeObject(forKey: key) }
    else { defaults.set(pending, forKey: key) }
  }
}

/// A random, device-only key can clear this installation's cached replies without
/// a subscription. Preferences hold only opaque Keychain references, never keys.
@MainActor final class ProChatDeletionStore {
  private let defaults: UserDefaults
  private let activeKey = "runnerChat.pro.deletionHandles"
  private let queue: ChatDataDeletionQueue
  private let keychain: any ChatDeletionKeychain

  init(defaults: UserDefaults, keychain: any ChatDeletionKeychain = DeviceChatDeletionKeychain()) {
    self.defaults = defaults
    self.keychain = keychain
    queue = ChatDataDeletionQueue(defaults: defaults, key: "runnerChat.pro.pendingDeletion")
  }

  private var handles: [String: String] {
    get { defaults.dictionary(forKey: activeKey) as? [String: String] ?? [:] }
    set { defaults.set(newValue, forKey: activeKey) }
  }

  func credential(for owner: String, environment: ChatServiceEnvironment) throws -> String {
    guard !owner.isEmpty else { throw ChatServiceError.unavailable }
    if let handle = handles[owner], !queue.hasPending(uid: handle),
      let stored = try keychain.read(handle) {
      guard stored.environment == environment else { throw ChatServiceError.verificationUnavailable }
      return stored.key
    }
    let handle = UUID().uuidString
    let credential = ChatDeletionCredential(key: UUID().uuidString, environment: environment)
    try keychain.save(credential, handle: handle)
    handles[owner] = handle
    return credential.key
  }

  func enqueue(owner: String) {
    guard let handle = handles[owner] else { return }
    queue.enqueue(uid: handle)
    handles.removeValue(forKey: owner)
  }

  func enqueueAll() {
    for owner in handles.keys { enqueue(owner: owner) }
  }

  func flush(deleting: @escaping @MainActor (ChatDeletionCredential) async throws -> Void) async {
    for handle in queue.pendingIDs {
      do {
        try await queue.flush(uid: handle) { [keychain] handle in
          // A cleared or replaced device can't recover the original device-only key.
          guard let credential = try keychain.read(handle) else { return }
          try await deleting(credential)
          try keychain.remove(handle)
        }
      } catch {
        // Keep the ticket until a later foreground or connected request.
        continue
      }
    }
  }
}

/// Persist the destination with the capability. Cleanup may run long after
/// expiry, on another account, or when StoreKit is unavailable.
struct ChatDeletionCredential: Codable {
  let key: String
  let environment: ChatServiceEnvironment
}

protocol ChatDeletionKeychain {
  func read(_ handle: String) throws -> ChatDeletionCredential?
  func save(_ value: ChatDeletionCredential, handle: String) throws
  func remove(_ handle: String) throws
}

struct DeviceChatDeletionKeychain: ChatDeletionKeychain {
  private func query(_ handle: String) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.run.mdo.analyze.track.chat-deletion",
     kSecAttrAccount as String: handle]
  }

  func read(_ handle: String) throws -> ChatDeletionCredential? {
    var item = query(handle)
    item[kSecReturnData as String] = true
    item[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(item as CFDictionary, &result)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = result as? Data,
      let credential = try? JSONDecoder().decode(ChatDeletionCredential.self, from: data),
      UUID(uuidString: credential.key) != nil
    else { throw ChatServiceError.unavailable }
    return credential
  }

  func save(_ value: ChatDeletionCredential, handle: String) throws {
    var item = query(handle)
    item[kSecValueData as String] = try JSONEncoder().encode(value)
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ChatServiceError.unavailable }
  }

  func remove(_ handle: String) throws {
    let status = SecItemDelete(query(handle) as CFDictionary)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw ChatServiceError.unavailable }
  }
}
