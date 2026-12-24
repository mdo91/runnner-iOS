import XCTest

@MainActor final class ChatDataDeletionQueueTests: XCTestCase {
  private func makeDefaults() -> UserDefaults {
    let name = "ChatDataDeletionQueueTests." + UUID().uuidString
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
  }

  private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<2_000 {
      if condition() { return }
      await Task.yield()
    }
    XCTFail("The expected cleanup state was not reached.", file: file, line: line)
  }

  func testConcurrentWaitersShareOneDeletionAndResumeOnlyAfterItFinishes() async throws {
    let queue = ChatDataDeletionQueue(defaults: makeDefaults())
    queue.enqueue(uid: "a")
    var calls = 0
    var release: CheckedContinuation<Void, Never>?
    let deleting: @MainActor (String) async throws -> Void = { _ in
      calls += 1
      await withCheckedContinuation { release = $0 }
    }
    let first = Task { try await queue.flush(uid: "a", deleting: deleting) }
    await settle { release != nil }
    var waiting = false
    let second = Task {
      waiting = true
      try await queue.flush(uid: "a", deleting: deleting)
    }
    await settle { waiting }
    XCTAssertEqual(calls, 1)
    XCTAssertTrue(queue.hasPending(uid: "a"))
    release?.resume()
    try await first.value
    try await second.value
    XCTAssertEqual(calls, 1)
    XCTAssertFalse(queue.hasPending(uid: "a"))
  }

  func testNewWithdrawalDuringDeletionIsCompletedBeforeWaitersResume() async throws {
    let queue = ChatDataDeletionQueue(defaults: makeDefaults())
    queue.enqueue(uid: "a")
    var calls = 0
    var releases: [CheckedContinuation<Void, Never>] = []
    let deleting: @MainActor (String) async throws -> Void = { _ in
      calls += 1
      await withCheckedContinuation { releases.append($0) }
    }
    let first = Task { try await queue.flush(uid: "a", deleting: deleting) }
    await settle { releases.count == 1 }
    queue.enqueue(uid: "a")
    releases[0].resume()
    await settle { releases.count == 2 }
    XCTAssertEqual(calls, 2)
    XCTAssertTrue(queue.hasPending(uid: "a"))
    let second = Task { try await queue.flush(uid: "a", deleting: deleting) }
    await Task.yield()
    releases[1].resume()
    try await first.value
    try await second.value
    XCTAssertFalse(queue.hasPending(uid: "a"))
    XCTAssertEqual(calls, 2)
  }

  func testFailedCleanupSurvivesRelaunchAndCanBeRetried() async throws {
    enum Failure: Error { case offline }
    let defaults = makeDefaults()
    let queue = ChatDataDeletionQueue(defaults: defaults)
    queue.enqueue(uid: "a")
    do {
      try await queue.flush(uid: "a") { _ in throw Failure.offline }
      XCTFail("Offline cleanup must fail.")
    } catch {}
    XCTAssertTrue(queue.hasPending(uid: "a"))
    let restored = ChatDataDeletionQueue(defaults: defaults)
    XCTAssertTrue(restored.hasPending(uid: "a"))
    var calls = 0
    try await restored.flush(uid: "a") { uid in
      XCTAssertEqual(uid, "a")
      calls += 1
    }
    XCTAssertEqual(calls, 1)
    XCTAssertFalse(restored.hasPending(uid: "a"))
    XCTAssertFalse(ChatDataDeletionQueue(defaults: defaults).hasPending(uid: "a"))
  }

  func testOneAccountsCleanupDoesNotBlockOrClearAnotherAccount() async throws {
    let queue = ChatDataDeletionQueue(defaults: makeDefaults())
    queue.enqueue(uid: "a")
    queue.enqueue(uid: "b")
    var release: CheckedContinuation<Void, Never>?
    let first = Task {
      try await queue.flush(uid: "a") { _ in
        await withCheckedContinuation { release = $0 }
      }
    }
    await settle { release != nil }
    try await queue.flush(uid: "b") { uid in XCTAssertEqual(uid, "b") }
    XCTAssertFalse(queue.hasPending(uid: "b"))
    XCTAssertTrue(queue.hasPending(uid: "a"))
    release?.resume()
    try await first.value
    XCTAssertFalse(queue.hasPending(uid: "a"))
  }

  func testLegacyOfflineWithdrawalsMigrateWithoutDroppingAccounts() async throws {
    let defaults = makeDefaults()
    defaults.set(["a", "b", "a"], forKey: "runnerChat.pendingDataDeletion")
    let queue = ChatDataDeletionQueue(defaults: defaults)
    XCTAssertTrue(queue.hasPending(uid: "a"))
    XCTAssertTrue(queue.hasPending(uid: "b"))
    try await queue.flush(uid: "a") { _ in }
    let restored = ChatDataDeletionQueue(defaults: defaults)
    XCTAssertFalse(restored.hasPending(uid: "a"))
    XCTAssertTrue(restored.hasPending(uid: "b"))
  }
}

private final class TestChatKeychain: ChatDeletionKeychain {
  var values = [String: ChatDeletionCredential]()
  var available = true
  func save(_ value: ChatDeletionCredential, handle: String) throws {
    guard available else { throw ChatServiceError.unavailable }
    values[handle] = value
  }
  func read(_ handle: String) throws -> ChatDeletionCredential? {
    guard available else { throw ChatServiceError.unavailable }
    return values[handle]
  }
  func remove(_ handle: String) throws { values.removeValue(forKey: handle) }
}

extension ChatDataDeletionQueueTests {
  func testExpiredProCanDeleteOfflineAndRotateKeysWithoutAffectingAnotherOwner() async throws {
    let defaults = makeDefaults()
    let keys = TestChatKeychain()
    let queue = ProChatDeletionStore(defaults: defaults, keychain: keys)
    let a = try queue.credential(for: "pro.a", environment: .production)
    let b = try queue.credential(for: "pro.b", environment: .sandbox)
    XCTAssertNotNil(UUID(uuidString: a))
    XCTAssertNotEqual(a, b)
    XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(a))

    queue.enqueue(owner: "pro.a")
    let rotated = try queue.credential(for: "pro.a", environment: .production)
    XCTAssertNotEqual(a, rotated)
    await queue.flush { _ in throw URLError(.notConnectedToInternet) }
    let relaunched = ProChatDeletionStore(defaults: defaults, keychain: keys)
    var removed = [String]()
    await relaunched.flush { removed.append($0.key) }
    await relaunched.flush { removed.append($0.key) }
    XCTAssertEqual(removed, [a])
    XCTAssertFalse(keys.values.values.contains { $0.key == a })
    XCTAssertEqual(try relaunched.credential(for: "pro.b", environment: .sandbox), b)
    XCTAssertEqual(try relaunched.credential(for: "pro.a", environment: .production), rotated)

    relaunched.enqueueAll()
    await relaunched.flush { removed.append($0.key) }
    XCTAssertEqual(Set(removed), [a, b, rotated])
    XCTAssertTrue(keys.values.isEmpty)
  }

  func testKeychainErrorCannotLosePendingDeletionOrIssueUnstoredCredential() async throws {
    let keys = TestChatKeychain()
    let queue = ProChatDeletionStore(defaults: makeDefaults(), keychain: keys)
    keys.available = false
    XCTAssertThrowsError(try queue.credential(for: "pro.a", environment: .production))
    keys.available = true
    let first = try queue.credential(for: "pro.a", environment: .production)
    keys.available = false
    XCTAssertThrowsError(try queue.credential(for: "pro.a", environment: .production))
    queue.enqueue(owner: "pro.a")
    await queue.flush { _ in XCTFail("Deletion must wait for a credential") }
    keys.available = true
    var removed = [String]()
    await queue.flush { removed.append($0.key) }
    XCTAssertEqual(removed, [first])
  }
}

extension ChatDataDeletionQueueTests {
  func testQueuedCleanupRetainsOriginalEnvironmentAfterExpiryAndRelaunch() async throws {
    let defaults = makeDefaults()
    let keys = TestChatKeychain()
    let initial = ProChatDeletionStore(defaults: defaults, keychain: keys)
    let sandbox = try initial.credential(for: "pro.sandbox", environment: .sandbox)
    let production = try initial.credential(for: "pro.production", environment: .production)
    XCTAssertThrowsError(try initial.credential(for: "pro.sandbox", environment: .production))
    initial.enqueueAll()
    var removed = [String: ChatServiceEnvironment]()
    await initial.flush { credential in
      if credential.environment == .sandbox { throw ChatServiceError.notConfigured }
      removed[credential.key] = credential.environment
    }
    XCTAssertEqual(removed, [production: .production])
    let restored = ProChatDeletionStore(defaults: defaults, keychain: keys)
    await restored.flush { credential in
      removed[credential.key] = credential.environment
    }
    XCTAssertEqual(removed, [production: .production, sandbox: .sandbox])
    XCTAssertTrue(keys.values.isEmpty)
  }
}
