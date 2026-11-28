import Foundation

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
