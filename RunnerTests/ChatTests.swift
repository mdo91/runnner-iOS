import Foundation
import HealthKit
import RunCore
import SwiftData
import XCTest

@MainActor private final class ControlledChatService: ChatServicing {
  struct Request {
    let prompt: String
    let context: ChatRunContext
    let continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
  }
  var requests: [Request] = []
  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    let (stream, continuation) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
    requests.append(Request(prompt: prompt, context: context, continuation: continuation))
    return stream
  }
}

@MainActor final class ChatTests: XCTestCase {
  private func defaults() -> UserDefaults {
    let name = "runner.chat.tests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
    return UserDefaults(suiteName: name)!
  }

  private func container() throws -> ModelContainer {
    try ModelContainer(
      for: ChatConversation.self, ChatMessage.self,
      configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
  }

  private func makeRun(distance: Double? = 5000, seconds: Double = 1500) -> RunData {
    let start = Date(timeIntervalSince1970: 1_790_000_000)
    return RunData(
      start: start, end: start.addingTimeInterval(seconds), duration: seconds,
      distanceMeters: distance, source: "Private workout source")
  }

  private func summary(units: UnitSystem = .metric) -> ChatRunContext {
    .make(snapshot: RunAnalyticsSnapshot(runs: [makeRun()]), units: units)
  }

  private func waitFor(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async {
    for _ in 0..<1000 {
      if condition() { return }
      await Task.yield()
    }
    XCTFail("The controlled chat operation did not settle", file: file, line: line)
  }

  func testIntentClassifierSupportsEnglishGermanAndRejectsUnsupportedQuestions() {
    XCTAssertEqual(ChatIntent.classify("Analyze my performance"), .performance)
    XCTAssertEqual(ChatIntent.classify("Was kann ich verbessern?"), .improvements)
    XCTAssertEqual(ChatIntent.classify("Wichtigste Erkenntnisse aus meinem Lauf"), .takeaways)
    XCTAssertEqual(ChatIntent.classify("Erkläre mein Tempo"), .pace)
    XCTAssertEqual(ChatIntent.classify("What will the weather be tomorrow?"), .unsupported)
    XCTAssertEqual(ChatIntent.suggestions, [.performance, .improvements, .takeaways, .pace])
  }

  func testContextUsesCachedMeasurementsAndPreservesMissingValues() throws {
    let workout = makeRun()
    let absent = ChatRunContext.make(
      snapshot: RunAnalyticsSnapshot(runs: [workout], metrics: [:]), units: .metric)
    XCTAssertFalse(absent.isSample)
    XCTAssertNil(absent.distanceMeters)
    XCTAssertNil(absent.movingSeconds)
    XCTAssertNil(absent.averagePaceSecondsPerKm)
    XCTAssertFalse(absent.sourceLabel.contains(workout.source))
    let present = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [workout]), units: .imperial)
    XCTAssertEqual(present.runID, workout.id)
    XCTAssertTrue(present.distanceText.contains("mi"))
    XCTAssertTrue(present.paceText.contains("/mi"))
    XCTAssertEqual(try JSONDecoder().decode(ChatRunContext.self, from: JSONEncoder().encode(present)), present)
    let sample = ChatRunContext.make(snapshot: .empty, units: .metric)
    XCTAssertTrue(sample.isSample)
    XCTAssertNil(sample.runID)
    XCTAssertNotEqual(sample.sourceLabel, present.sourceLabel)
  }

  func testEmptyNotReadyAndOverlongPromptsNeverCreateAChat() throws {
    let store = try container()
    let service = ControlledChatService()
    let model = ChatModel(service: service, defaults: defaults())
    model.configure(context: store.mainContext)
    model.draft = " \n "
    model.send(context: summary())
    model.draft = "Analyze my performance"
    model.send(context: nil)
    XCTAssertNotNil(model.error)
    model.draft = String(repeating: "a", count: 2001)
    model.send(context: summary())
    XCTAssertNotNil(model.error)
    XCTAssertFalse(model.isGenerating)
    XCTAssertTrue(service.requests.isEmpty)
    XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<ChatConversation>()).isEmpty)
  }

  func testSingleFlightAndLaterMessagesUseFirstFrozenContext() async throws {
    let store = try container()
    let service = ControlledChatService()
    let model = ChatModel(service: service, defaults: defaults())
    model.configure(context: store.mainContext)
    let first = summary()
    model.draft = "Analyze my performance"
    model.send(context: first)
    await waitFor { service.requests.count == 1 }
    model.draft = "Explain my pace"
    model.send(context: summary(units: .imperial))
    XCTAssertEqual(model.messages.count, 2)
    service.requests[0].continuation.yield(.chunk("First response"))
    service.requests[0].continuation.finish()
    await waitFor { !model.isGenerating }
    model.send(context: summary(units: .imperial))
    await waitFor { service.requests.count == 2 }
    XCTAssertEqual(service.requests[1].context, first)
    XCTAssertEqual(model.currentContext, first)
    XCTAssertEqual(model.messages.filter(\.isUser).count, 2)
    model.stop()
  }

  func testStopPreservesPartialAndRetryReusesAssistantWithoutDuplicatingUser() async throws {
    let store = try container()
    let service = ControlledChatService()
    let model = ChatModel(service: service, defaults: defaults())
    model.configure(context: store.mainContext)
    model.draft = "Explain my pace"
    model.send(context: summary())
    await waitFor { service.requests.count == 1 }
    service.requests[0].continuation.yield(.chunk("Partial answer"))
    await waitFor { model.messages.last?.text == "Partial answer" }
    let assistantID = try XCTUnwrap(model.messages.last?.id)
    model.stop()
    service.requests[0].continuation.yield(.chunk(" stale update"))
    await Task.yield()
    XCTAssertEqual(model.messages.last?.status, .stopped)
    XCTAssertEqual(model.messages.last?.text, "Partial answer")
    model.retry()
    await waitFor { service.requests.count == 2 }
    XCTAssertEqual(model.messages.count, 2)
    XCTAssertEqual(model.messages.last?.id, assistantID)
    XCTAssertEqual(service.requests[0].context, service.requests[1].context)
    service.requests[1].continuation.yield(.chunk("Complete replacement"))
    service.requests[1].continuation.finish()
    await waitFor { !model.isGenerating }
    XCTAssertEqual(model.messages.last?.status, .completed)
    XCTAssertEqual(model.messages.last?.text, "Complete replacement")
  }

  func testChatSwitchCancelsAndRestoresDraftWithoutCrossChatWrites() async throws {
    let store = try container()
    let service = ControlledChatService()
    let preferences = defaults()
    let model = ChatModel(service: service, defaults: preferences)
    model.configure(context: store.mainContext)
    model.draft = "Analyze my performance"
    model.send(context: summary())
    await waitFor { service.requests.count == 1 }
    let first = try XCTUnwrap(model.conversation)
    model.draft = "Draft for the first chat"
    model.newChat()
    XCTAssertEqual(first.messages.last(where: { !$0.isUser })?.status, .stopped)
    XCTAssertTrue(model.draft.isEmpty)
    model.draft = "Explain my pace"
    model.send(context: summary(units: .imperial))
    await waitFor { service.requests.count == 2 }
    let second = try XCTUnwrap(model.conversation)
    model.select(first)
    service.requests[1].continuation.yield(.chunk("Wrong chat"))
    await Task.yield()
    XCTAssertEqual(model.draft, "Draft for the first chat")
    XCTAssertEqual(model.conversation?.id, first.id)
    XCTAssertFalse(first.messages.contains(where: { $0.text.contains("Wrong chat") }))
    XCTAssertEqual(second.messages.last(where: { !$0.isUser })?.status, .stopped)
    let restored = ChatModel(service: service, defaults: preferences)
    restored.configure(context: store.mainContext)
    XCTAssertEqual(restored.conversation?.id, first.id)
    XCTAssertEqual(restored.draft, "Draft for the first chat")
  }

  func testRepeatedConfigureDoesNotInterruptLiveStreamOrReplaceSelectedChat() async throws {
    let store = try container()
    let service = ControlledChatService()
    let model = ChatModel(service: service, defaults: defaults())
    model.configure(context: store.mainContext)
    model.draft = "Analyze my performance"
    model.send(context: summary())
    await waitFor { service.requests.count == 1 }
    service.requests[0].continuation.yield(.chunk("Still streaming"))
    await waitFor { model.messages.last?.status == .streaming }
    let selected = model.conversation?.id
    model.configure(context: store.mainContext)
    XCTAssertEqual(model.conversation?.id, selected)
    XCTAssertTrue(model.isGenerating)
    XCTAssertEqual(model.messages.last?.status, .streaming)
    model.stop()
  }

  func testClearDataInvalidationPreventsLateResponseFromRecreatingMessages() async throws {
    let store = try container()
    let service = ControlledChatService()
    let model = ChatModel(service: service, defaults: defaults())
    model.configure(context: store.mainContext)
    model.draft = "Explain my pace"
    model.send(context: summary())
    await waitFor { service.requests.count == 1 }
    model.clearLocalData()
    try store.mainContext.delete(model: ChatConversation.self)
    try store.mainContext.delete(model: ChatMessage.self)
    try store.mainContext.save()
    service.requests[0].continuation.yield(.chunk("Late response"))
    service.requests[0].continuation.finish()
    await Task.yield()
    XCTAssertNil(model.conversation)
    XCTAssertTrue(model.draft.isEmpty)
    XCTAssertFalse(model.isGenerating)
    XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<ChatMessage>()).isEmpty)
    XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<ChatConversation>()).isEmpty)
  }

  func testSaveFailureIsVisibleAndDoesNotStartServiceOrDuplicateRetryTurn() async throws {
    let store = try container()
    let service = ControlledChatService()
    var fail = false
    let model = ChatModel(service: service, defaults: defaults(), save: { context in
      if fail { throw CocoaError(.fileWriteOutOfSpace) }
      try context.save()
    })
    model.configure(context: store.mainContext)
    fail = true
    model.draft = "Explain my pace"
    model.send(context: summary())
    XCTAssertFalse(model.isGenerating)
    XCTAssertNotNil(model.error)
    XCTAssertEqual(model.messages.last?.status, .failed)
    XCTAssertTrue(service.requests.isEmpty)
    fail = false
    model.retry()
    await waitFor { service.requests.count == 1 }
    XCTAssertEqual(model.messages.count, 2)
    service.requests[0].continuation.yield(.chunk("Saved retry"))
    service.requests[0].continuation.finish()
    await waitFor { !model.isGenerating }
    XCTAssertNil(model.error)
    XCTAssertEqual(model.messages.last?.status, .completed)
  }

  func testMockFailureRetriesAndUnknownPromptGetsHelpfulScopeExplanation() async throws {
    let service = MockChatService(preparationDelay: 0, chunkDelay: 0, scenario: "failure", pause: { _ in })
    do {
      for try await _ in service.stream(prompt: "Explain my pace", context: summary()) {}
      XCTFail("The failure fixture should fail once")
    } catch { XCTAssertTrue(error is ChatServiceError) }
    var retried = ""
    for try await event in service.stream(prompt: "Explain my pace", context: summary()) {
      if case .chunk(let text) = event { retried += text }
    }
    XCTAssertFalse(retried.isEmpty)
    var unsupported = ""
    for try await event in service.stream(prompt: "Book a flight to Tokyo", context: summary()) {
      if case .chunk(let text) = event { unsupported += text }
    }
    XCTAssertEqual(unsupported, "Chat.reply.unsupported".localized)
    XCTAssertNotEqual(unsupported, retried)
    let absent = ChatRunContext.make(
      snapshot: RunAnalyticsSnapshot(runs: [makeRun(distance: nil)]), units: .metric)
    var missingPace = ""
    for try await event in service.stream(prompt: "Explain my pace", context: absent) {
      if case .chunk(let text) = event { missingPace += text }
    }
    XCTAssertTrue(missingPace.contains("Chat.reply.paceUnavailable".localized(language: absent.language)))
  }

  func testSavedChatsReopenAndNormalizeInterruptedMessagesThenCascadeDelete() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-chat-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("runs.store")
    let preferences = defaults()
    let chatID = UUID()
    try autoreleasepool {
      let saved = try ModelContainer(
        for: ChatConversation.self, ChatMessage.self,
        configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
      let chat = ChatConversation(id: chatID, title: "Saved conversation", contextData: try JSONEncoder().encode(summary()))
      chat.draftText = "Unsent follow-up"
      saved.mainContext.insert(chat)
      let message = ChatMessage(role: .assistant, text: "Saved partial", position: 0, status: .streaming)
      saved.mainContext.insert(message)
      chat.messages.append(message)
      message.conversation = chat
      try saved.mainContext.save()
      preferences.set(chatID.uuidString, forKey: "runnerChat.selectedConversation")
    }
    let reopened = try ModelContainer(
      for: ChatConversation.self, ChatMessage.self,
      configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
    let model = ChatModel(service: ControlledChatService(), defaults: preferences)
    model.configure(context: reopened.mainContext)
    XCTAssertNil(model.error)
    XCTAssertEqual(model.conversation?.id, chatID)
    XCTAssertEqual(model.draft, "Unsent follow-up")
    XCTAssertEqual(model.messages.first?.status, .stopped)
    XCTAssertEqual(model.messages.first?.text, "Saved partial")
    model.delete(try XCTUnwrap(model.conversation))
    XCTAssertNil(model.conversation)
    XCTAssertTrue(try reopened.mainContext.fetch(FetchDescriptor<ChatMessage>()).isEmpty)
  }

  func testAddingChatEntitiesToFullHealthSchemaPreservesExistingData() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runner-chat-migration-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("runs.store")
    let workout = makeRun()
    let measurementID = UUID()
    let deletedID = UUID()
    try autoreleasepool {
      let old = try ModelContainer(
        for: RecordedRun.self, HealthCheckpoint.self, HealthMeasurement.self,
        CloudSyncCheckpoint.self, DeletedHealthRecord.self,
        configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
      old.mainContext.insert(try RecordedRun(workout))
      let checkpoint = HealthCheckpoint(key: "workouts")
      checkpoint.anchor = Data([1, 2, 3])
      old.mainContext.insert(checkpoint)
      old.mainContext.insert(HealthMeasurement(id: measurementID, kind: "VO2", value: 42, date: workout.start))
      old.mainContext.insert(CloudSyncCheckpoint(key: "saved-cloud", payloadDigest: "saved-digest"))
      old.mainContext.insert(DeletedHealthRecord(id: deletedID, kind: "run"))
      try old.mainContext.save()
    }
    let upgraded = try ModelContainer(
      for: RecordedRun.self, HealthCheckpoint.self, HealthMeasurement.self,
      CloudSyncCheckpoint.self, DeletedHealthRecord.self, ChatConversation.self, ChatMessage.self,
      configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<RecordedRun>()).first?.run, workout)
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<HealthCheckpoint>()).first?.anchor, Data([1, 2, 3]))
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<HealthMeasurement>()).first?.id, measurementID)
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<CloudSyncCheckpoint>()).first?.payloadDigest, "saved-digest")
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<DeletedHealthRecord>()).first?.id, deletedID)
    XCTAssertTrue(try upgraded.mainContext.fetch(FetchDescriptor<ChatConversation>()).isEmpty)
    let chat = ChatConversation(title: "First chat after upgrade", contextData: try JSONEncoder().encode(summary()))
    upgraded.mainContext.insert(chat)
    try upgraded.mainContext.save()
    XCTAssertEqual(try upgraded.mainContext.fetch(FetchDescriptor<ChatConversation>()).count, 1)
  }
}


@MainActor private final class ControlledLiveChatService: ChatServicing {
  let isLive = true
  struct Request {
    let input: ChatRequest
    let continuation: AsyncThrowingStream<ChatStreamEvent, Error>.Continuation
  }
  var requests: [Request] = []
  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    AsyncThrowingStream { $0.finish(throwing: ChatServiceError.invalidResponse) }
  }
  func stream(request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    let (stream, continuation) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
    requests.append(Request(input: request, continuation: continuation))
    return stream
  }
}

@MainActor final class LiveChatModelTests: XCTestCase {
  private let profile = RunnerChatProfile(ageYears: 30, heightCm: 170, weightKg: 70)

  private func setup() throws -> (ModelContainer, ControlledLiveChatService, ChatModel) {
    let store = try ModelContainer(
      for: ChatConversation.self, ChatMessage.self,
      configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    let name = "runner.live.chat.tests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
    let service = ControlledLiveChatService()
    let model = ChatModel(service: service, defaults: UserDefaults(suiteName: name)!)
    model.configure(context: store.mainContext)
    return (store, service, model)
  }

  private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<1000 {
      if condition() { return }
      await Task.yield()
    }
    XCTFail("Chat operation did not settle", file: file, line: line)
  }

  func testLiveChatRequiresIdentityProfileAndConsentButNotAWorkout() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.draft = "How do I start running?"
    model.send(context: nil)
    model.bindSession(uid: "runner-a", profile: nil, consentVersion: nil)
    model.draft = "How do I start running?"
    model.send(context: nil)
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: nil)
    model.send(context: nil)
    XCTAssertTrue(service.requests.isEmpty)
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    XCTAssertNil(service.requests[0].input.workout)
    XCTAssertEqual(service.requests[0].input.ownerUID, "runner-a")
    service.requests[0].continuation.yield(.chunk("Start with a comfortable run-walk session."))
    service.requests[0].continuation.finish()
    await settle { !model.isGenerating }
    XCTAssertEqual(model.messages.last?.status, .completed)
    XCTAssertEqual(model.conversation?.modeRaw, "live")
  }

  func testLiveRetryReusesImmutableRequestAndDoesNotDuplicateTheQuestion() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "How can I improve my running pace?"
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let original = service.requests[0].input
    service.requests[0].continuation.finish(throwing: URLError(.networkConnectionLost))
    await settle { !model.isGenerating }
    var edited = profile
    edited.weightKg = 72
    model.bindSession(uid: "runner-a", profile: edited, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.retry()
    await settle { service.requests.count == 2 }
    XCTAssertEqual(service.requests[1].input.requestId, original.requestId)
    XCTAssertEqual(service.requests[1].input.profile, original.profile)
    XCTAssertEqual(service.requests[1].input.prompt, original.prompt)
    XCTAssertEqual(model.messages.filter(\.isUser).count, 1)
    model.stop()
  }

  func testAccountSwitchDoesNotExposeOrMutateAnotherAccountsConversation() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain easy running."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let first = try XCTUnwrap(model.conversation)
    model.bindSession(uid: "runner-b", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    XCTAssertNil(model.conversation)
    XCTAssertFalse(model.canView(first))
    service.requests[0].continuation.yield(.chunk("Late account A response"))
    await Task.yield()
    XCTAssertFalse(first.messages.contains { $0.text.contains("Late account") })
    model.select(first)
    XCTAssertNil(model.conversation)
    model.draft = "Explain running recovery."
    model.send(context: nil)
    await settle { service.requests.count == 2 }
    XCTAssertEqual(model.conversation?.ownerUID, "runner-b")
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    XCTAssertEqual(model.conversation?.id, first.id)
    XCTAssertEqual(model.messages.last?.status, .stopped)
  }

  func testLegacyDemoIsRetainedReadOnlyAndNeverSentToTheBackend() async throws {
    let (store, service, model) = try setup()
    let legacy = ChatConversation(title: "Saved demo")
    store.mainContext.insert(legacy)
    try store.mainContext.save()
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    XCTAssertNil(model.conversation)
    model.select(legacy)
    XCTAssertTrue(model.isReadOnly)
    model.draft = "Explain running pace."
    model.send(context: nil)
    XCTAssertTrue(service.requests.isEmpty)
    model.newChat()
    model.draft = "Explain running pace."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    XCTAssertTrue(service.requests[0].input.history.isEmpty)
    model.stop()
  }

  func testUnchangedRestoredSessionDoesNotInterruptReplyAndWithdrawalDoes() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain running training."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    XCTAssertTrue(model.isGenerating)
    XCTAssertEqual(service.requests.count, 1)
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: nil)
    XCTAssertFalse(model.isGenerating)
    service.requests[0].continuation.yield(.chunk("Late consent-withdrawn response"))
    await Task.yield()
    XCTAssertFalse(model.messages.contains { $0.text.contains("Late consent") })
  }

  func testAccountDeletionPurgesOnlyThatAccountsLiveConversations() async throws {
    let (store, service, model) = try setup()
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain easy running."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let ownedID = try XCTUnwrap(model.conversation).id
    let other = ChatConversation(title: "Other runner", ownerUID: "runner-b", modeRaw: "live")
    let legacy = ChatConversation(title: "Saved demo")
    store.mainContext.insert(other)
    store.mainContext.insert(legacy)
    try store.mainContext.save()
    try model.deleteAccountData(uid: "runner-a")
    service.requests[0].continuation.yield(.chunk("Late deleted response"))
    await Task.yield()
    let saved = try store.mainContext.fetch(FetchDescriptor<ChatConversation>())
    XCTAssertFalse(saved.contains { $0.id == ownedID })
    XCTAssertEqual(Set(saved.map(\.id)), Set([other.id, legacy.id]))
    XCTAssertNil(model.conversation)
    XCTAssertFalse(model.hasSessionAccess)
  }

  func testWirePayloadExcludesLocalUIDAndSampleWorkout() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "private-runner-uid", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain running pace."
    let sample = ChatRunContext.make(snapshot: .empty, units: .metric)
    model.send(context: sample)
    XCTAssertTrue(service.requests.isEmpty)
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let data = try JSONEncoder().encode(service.requests[0].input)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertNil(payload["ownerUID"])
    XCTAssertNil(payload["workout"])
    XCTAssertEqual(payload["consentVersion"] as? String, RunnerChatProfile.currentConsentVersion)
    model.stop()
  }

  func testDefinitiveProviderFailureCreatesFreshExplicitRetryButKeepsOriginalInput() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain running recovery."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let original = service.requests[0].input
    service.requests[0].continuation.finish(throwing: ChatServiceError.providerFailure)
    await settle { !model.isGenerating }
    model.retry()
    await settle { service.requests.count == 2 }
    XCTAssertNotEqual(service.requests[1].input.requestId, original.requestId)
    XCTAssertEqual(service.requests[1].input.profile, original.profile)
    XCTAssertEqual(service.requests[1].input.prompt, original.prompt)
    XCTAssertEqual(model.messages.filter(\.isUser).count, 1)
    model.stop()
  }

  func testClearedReceiptRequiresExplicitRetryWithFreshIDAndFrozenInput() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.draft = "Explain running recovery."
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    let original = service.requests[0].input
    service.requests[0].continuation.finish(throwing: URLError(.networkConnectionLost))
    await settle { !model.isGenerating }
    var edited = profile
    edited.weightKg = 72
    model.bindSession(uid: "runner-a", profile: edited, consentVersion: RunnerChatProfile.currentConsentVersion)
    model.retry()
    await settle { service.requests.count == 2 }
    XCTAssertEqual(service.requests[1].input.requestId, original.requestId)
    service.requests[1].continuation.finish(throwing: ChatServiceError.dataCleared)
    await settle { !model.isGenerating }
    XCTAssertEqual(service.requests.count, 2)
    model.retry()
    await settle { service.requests.count == 3 }
    let retried = service.requests[2].input
    XCTAssertNotEqual(retried.requestId, original.requestId)
    XCTAssertEqual(retried.conversationId, original.conversationId)
    XCTAssertEqual(retried.profile, original.profile)
    XCTAssertEqual(retried.prompt, original.prompt)
    XCTAssertEqual(model.messages.filter(\.isUser).count, 1)
    model.stop()
  }

  func testOversizedUTF8PromptPreservesDraftWithoutCreatingAConversation() throws {
    let (store, service, model) = try setup()
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    let prompt = String(repeating: "🏃", count: 1800)
    model.draft = prompt
    model.send(context: nil)
    XCTAssertEqual(model.draft, prompt)
    XCTAssertFalse(model.isGenerating)
    XCTAssertTrue(service.requests.isEmpty)
    XCTAssertTrue(try store.mainContext.fetch(FetchDescriptor<ChatConversation>()).isEmpty)
  }

  func testLongConversationDropsOldHistoryToRespectTheWireBudget() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    for turn in 0..<4 {
      model.draft = "Explain running training step \(turn)."
      model.send(context: nil)
      await settle { service.requests.count == turn + 1 }
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      encoder.outputFormatting = .sortedKeys
      XCTAssertLessThanOrEqual(try encoder.encode(service.requests[turn].input).count, ChatRequest.maximumEncodedBytes)
      service.requests[turn].continuation.yield(.chunk(String(repeating: "Running advice. ", count: 200)))
      service.requests[turn].continuation.finish()
      await settle { !model.isGenerating }
    }
    XCTAssertLessThan(service.requests.last!.input.history.count, 6)
  }

  func testSSEByteDecoderPreservesBlankLinesAndSplitUTF8ForAllLineEndings() throws {
    for newline in ["\n", "\r\n", "\r"] {
      var decoder = ChatSSEDecoder()
      let text = "event: delta\(newline)data: {\"text\":\"Läufe 🏃\"}\(newline)\(newline)"
        + "event: completed\(newline)data: {}\(newline)\(newline)"
      var frames: [ChatSSEParser.Frame] = []
      for byte in text.utf8 {
        if let frame = try decoder.receive(byte) { frames.append(frame) }
      }
      XCTAssertEqual(frames.map(\.event), ["delta", "completed"])
      let delta = try XCTUnwrap(JSONSerialization.jsonObject(with: frames[0].data) as? [String: String])
      XCTAssertEqual(delta["text"], "Läufe 🏃")
    }
  }

  func testSSEByteDecoderRejectsInvalidUTF8AndUnboundedLines() throws {
    var invalid = ChatSSEDecoder()
    XCTAssertNil(try invalid.receive(0xFF))
    XCTAssertThrowsError(try invalid.receive(10))
    var oversized = ChatSSEDecoder()
    for _ in 0..<65_536 { XCTAssertNil(try oversized.receive(65)) }
    XCTAssertThrowsError(try oversized.receive(65))
  }

  func testSSEParserHandlesCommentsMultilineFramesAndRejectsOversizedFrames() throws {
    var parser = ChatSSEParser()
    XCTAssertNil(try parser.receive(": keepalive"))
    XCTAssertNil(try parser.receive("event: delta"))
    XCTAssertNil(try parser.receive("data: {\"text\":"))
    XCTAssertNil(try parser.receive("data: \"Ready\"}"))
    let frame = try XCTUnwrap(parser.receive(""))
    XCTAssertEqual(frame.event, "delta")
    let object = try XCTUnwrap(JSONSerialization.jsonObject(with: frame.data) as? [String: String])
    XCTAssertEqual(object["text"], "Ready")
    XCTAssertThrowsError(try parser.receive("data: " + String(repeating: "x", count: 65_537)))
  }
}


extension ChatTests {
  func testRichWorkoutContextCarriesRecordedSummarySplitsZonesAndRecoveryWithoutIdentifiers() throws {
    var run = makeRun(distance: 4000, seconds: 1200)
    run.source = "Nina's private watch"
    run.sourceBundle = "com.apple.health"
    run.activeEnergyKcal = 240.04
    run.totalEnergyKcal = 280.96
    run.recordedElevationGainMeters = 7
    run.perceivedEffort = 4
    run.weatherTemperatureCelsius = -4.5
    run.weatherHumidityPercent = 51
    run.distances = (0..<20).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 60),
        end: run.start.addingTimeInterval(Double(index + 1) * 60), value: 200)
    }
    run.heartRate = (0..<120).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 10), value: 140)
    }
    run.dynamics["HKQuantityTypeIdentifierRunningPower"] = (0..<120).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 10), value: 190)
    }
    run.dynamics["HKQuantityTypeIdentifierStepCount"] = (0..<20).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 60),
        end: run.start.addingTimeInterval(Double(index + 1) * 60), value: 170)
    }
    run.postWorkoutHeartRate = [TimedValue(start: run.end.addingTimeInterval(60), value: 110),
      TimedValue(start: run.end.addingTimeInterval(180), value: 90)]
    run.route = [RoutePoint(timestamp: run.start, latitude: 41, longitude: 29)]
    let context = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric,
      zones: HeartRateZones(maximum: 190))
    XCTAssertEqual(context.elapsedSeconds, 1200)
    XCTAssertEqual(context.activeEnergyKcal, 240.04)
    XCTAssertEqual(context.totalEnergyKcal, 280.96)
    XCTAssertEqual(context.elevationGainMeters, 7)
    XCTAssertEqual(context.averagePowerWatts, 190)
    XCTAssertEqual(context.averageCadenceStepsPerMinute, 170)
    XCTAssertEqual(context.perceivedEffort, 4)
    XCTAssertEqual(context.weatherTemperatureCelsius, -4.5)
    XCTAssertEqual(context.weatherHumidityPercent, 51)
    XCTAssertEqual(context.maxHeartRate, 140)
    XCTAssertEqual(context.splits?.count, 4)
    XCTAssertEqual(context.splits?.first?.averagePowerWatts, 190)
    XCTAssertEqual(context.splits?.first?.averageCadenceStepsPerMinute, 170)
    XCTAssertEqual(context.heartRateZones?.count, 5)
    XCTAssertEqual(context.heartRateZones?.map(\.seconds).reduce(0,+), 1200)
    XCTAssertEqual(context.postWorkoutHeartRate?.count, 1)
    XCTAssertEqual(context.postWorkoutHeartRate?.first?.bpm, 110)
    let payload = try JSONEncoder().encode(context)
    XCTAssertEqual(try JSONDecoder().decode(ChatRunContext.self, from: payload), context)
    let text = String(decoding: payload, as: UTF8.self)
    XCTAssertFalse(text.contains("Nina"))
    XCTAssertFalse(text.contains("latitude"))
    XCTAssertFalse(text.contains("sourceBundle"))
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String:Any])
    let splits = try XCTUnwrap(json["splits"] as? [[Any]])
    XCTAssertEqual(splits.first?.count, 7)
  }

  func testLegacyChatContextDecodesAndMissingMetricsNeverBecomeFakeCharts() throws {
    let legacy: [String:Any] = ["isSample":false,"date":1000,"distanceMeters":5000,
      "movingSeconds":1500,"averagePaceSecondsPerKm":300,"pacingVariation":0.04,
      "unitRaw":"metric","language":"en"]
    let context = try JSONDecoder().decode(ChatRunContext.self,
      from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertEqual(context.pacingVariation, 0.04)
    XCTAssertNil(context.splits)
    XCTAssertNil(context.paceSeries)
    XCTAssertNil(context.totalEnergyKcal)
    XCTAssertNil(context.postWorkoutHeartRate)
    XCTAssertNil(context.weatherTemperatureCelsius)
    XCTAssertNil(context.weatherHumidityPercent)
    let absent = summary()
    XCTAssertNil(absent.averageCadenceStepsPerMinute)
    XCTAssertNil(absent.averagePowerWatts)
    XCTAssertNil(absent.totalEnergyKcal)
    XCTAssertNil(absent.paceSeries)
    XCTAssertNil(absent.splits)
    XCTAssertNil(absent.heartRateZones)
  }

  func testLargeWorkoutContextBoundsSeriesAndKeepsFirstAndLastMeasuredSplits() {
    var run = makeRun(distance: 100_000, seconds: 30_000)
    run.distances = (0..<100).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 300),
        end: run.start.addingTimeInterval(Double(index + 1) * 300), value: 1000)
    }
    run.dynamics["HKQuantityTypeIdentifierRunningSpeed"] = (0..<3000).map { index in
      TimedValue(start: run.start.addingTimeInterval(Double(index) * 10), value: 10.0/3.0)
    }
    let context = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric)
    XCTAssertEqual(context.totalSplitCount, 100)
    XCTAssertEqual(context.splits?.count, 64)
    XCTAssertEqual(context.splits?.first?.index, 1)
    XCTAssertEqual(context.splits?.last?.index, 100)
    XCTAssertTrue(context.hasMoreSplits)
    XCTAssertLessThanOrEqual(context.paceSeries?.count ?? 0, 64)
    XCTAssertEqual(context.paceSeries?.first?.elapsedSeconds, 0)
    XCTAssertEqual(context.paceSeries?.last?.elapsedSeconds, 29_990)
  }
}


extension LiveChatModelTests {
  func testRichWorkoutTransportKeepsFullLocalCardAndPreservesSummaryAndFinish() async throws {
    let (store, service, model) = try setup()
    _ = store
    var runner = profile
    runner.gender = .female
    model.bindSession(uid: "runner-a", profile: runner, consentVersion: RunnerChatProfile.currentConsentVersion)
    var workout = ChatRunContext(isSample: false, date: Date(timeIntervalSince1970: 1000), runID: UUID(),
      distanceMeters: 64000, movingSeconds: 21600, averagePaceSecondsPerKm: 337.5,
      averageHeartRate: 140, pacingVariation: 0.04, unitRaw: "metric", language: .english)
    workout.elapsedSeconds = 22000
    workout.activeEnergyKcal = 3800
    workout.splits = (1...64).map { ChatRunSplit(index: $0, distanceMeters: 1000, movingSeconds: 337.5,
      averagePaceSecondsPerKm: 337.5, averageHeartRate: 140, averagePowerWatts: 185,
      averageCadenceStepsPerMinute: 170) }
    workout.totalSplitCount = 64
    workout.paceSeries = (0..<64).map { ChatPacePoint(elapsedSeconds: Double($0) * 337.5,
      distanceMeters: Double($0) * 1000, secondsPerKm: 337.5, segment: 0) }
    model.draft = String(repeating: "Lauftraining ", count: 140)
    model.send(context: workout)
    await settle { service.requests.count == 1 }
    let request = service.requests[0].input
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = .sortedKeys
    XCTAssertLessThanOrEqual(try encoder.encode(request).count, ChatRequest.maximumEncodedBytes)
    XCTAssertEqual(request.profile.gender, .female)
    XCTAssertEqual(request.workout?.activeEnergyKcal, 3800)
    XCTAssertEqual(request.workout?.splits?.first?.index, 1)
    XCTAssertEqual(request.workout?.splits?.last?.index, 64)
    XCTAssertEqual(request.workout?.totalSplitCount, 64)
    XCTAssertEqual(model.currentContext?.splits?.count, 64)
    XCTAssertEqual(model.currentContext?.paceSeries?.count, 64)
    XCTAssertEqual(model.currentContext?.pacingVariation, 0.04)
    model.stop()
  }

  func testLegacyAttachmentUpgradeDoesNotRewriteAnImmutableRetry() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    let old = ChatRunContext(isSample: false, date: Date(timeIntervalSince1970: 1000), runID: UUID(),
      distanceMeters: 5000, movingSeconds: 1500, averagePaceSecondsPerKm: 300,
      averageHeartRate: nil, pacingVariation: nil, unitRaw: "metric", language: .english)
    model.draft = "Explain this run."
    model.send(context: old)
    await settle { service.requests.count == 1 }
    let original = service.requests[0].input
    var rich = old
    rich.elapsedSeconds = 1510
    rich.activeEnergyKcal = 300
    XCTAssertFalse(model.upgradeAttachedWorkout(rich))
    service.requests[0].continuation.finish(throwing: URLError(.networkConnectionLost))
    await settle { !model.isGenerating }
    XCTAssertTrue(model.upgradeAttachedWorkout(rich))
    XCTAssertEqual(model.currentContext?.activeEnergyKcal, 300)
    var newlyAuthorized = rich
    newlyAuthorized.averageCadenceStepsPerMinute = 171
    newlyAuthorized.averagePowerWatts = 184
    XCTAssertTrue(model.upgradeAttachedWorkout(newlyAuthorized))
    XCTAssertEqual(model.currentContext?.averageCadenceStepsPerMinute, 171)
    XCTAssertEqual(model.currentContext?.averagePowerWatts, 184)
    var differentRun = ChatRunContext(isSample: false, date: old.date, runID: UUID(),
      distanceMeters: 10000, movingSeconds: 3000, averagePaceSecondsPerKm: 300,
      averageHeartRate: 150, pacingVariation: nil, unitRaw: "metric", language: .english)
    differentRun.elapsedSeconds = 3000
    XCTAssertFalse(model.upgradeAttachedWorkout(differentRun))
    model.retry()
    await settle { service.requests.count == 2 }
    XCTAssertEqual(service.requests[1].input.requestId, original.requestId)
    XCTAssertNil(service.requests[1].input.workout?.elapsedSeconds)
    XCTAssertNil(service.requests[1].input.workout?.activeEnergyKcal)
    model.stop()
  }
}


extension ChatTests {
  func testRecordedWeatherMetadataNormalizesTemperatureAndHumidityExactlyOnce() throws {
    let weather = RecordedWorkoutWeather.parse([
      HKMetadataKeyWeatherTemperature: HKQuantity(unit: .degreeFahrenheit(), doubleValue: 43),
      HKMetadataKeyWeatherHumidity: HKQuantity(unit: .percent(), doubleValue: 0.51)
    ])
    XCTAssertEqual(try XCTUnwrap(weather.temperatureCelsius), (43.0 - 32) * 5 / 9, accuracy: 0.001)
    XCTAssertEqual(try XCTUnwrap(weather.humidityPercent), 51, accuracy: 0.001)
    let freezing = RecordedWorkoutWeather.parse([
      HKMetadataKeyWeatherTemperature: HKQuantity(unit: .degreeCelsius(), doubleValue: -8),
      HKMetadataKeyWeatherHumidity: HKQuantity(unit: .percent(), doubleValue: 1)
    ])
    XCTAssertEqual(freezing.temperatureCelsius, -8)
    XCTAssertEqual(freezing.humidityPercent, 100)
    let dry = RecordedWorkoutWeather.parse([
      HKMetadataKeyWeatherHumidity: HKQuantity(unit: .percent(), doubleValue: 0)
    ])
    XCTAssertEqual(dry.humidityPercent, 0)
    XCTAssertNil(dry.temperatureCelsius)
  }

  func testWeatherMetadataRejectsMissingInvalidOrIncompatibleQuantities() {
    let absent = RecordedWorkoutWeather.parse(nil)
    XCTAssertNil(absent.temperatureCelsius)
    XCTAssertNil(absent.humidityPercent)
    let malformed = RecordedWorkoutWeather.parse([
      HKMetadataKeyWeatherTemperature: HKQuantity(unit: .meter(), doubleValue: 12),
      HKMetadataKeyWeatherHumidity: HKQuantity(unit: .count(), doubleValue: 51)
    ])
    XCTAssertNil(malformed.temperatureCelsius)
    XCTAssertNil(malformed.humidityPercent)
    let outOfRange = RecordedWorkoutWeather.parse([
      HKMetadataKeyWeatherTemperature: HKQuantity(unit: .degreeCelsius(), doubleValue: 90),
      HKMetadataKeyWeatherHumidity: HKQuantity(unit: .percent(), doubleValue: 51)
    ])
    XCTAssertNil(outOfRange.temperatureCelsius)
    XCTAssertNil(outOfRange.humidityPercent)
    var run = makeRun()
    run.weatherTemperatureCelsius = .infinity
    run.weatherHumidityPercent = 101
    let context = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric)
    XCTAssertNil(context.weatherTemperatureCelsius)
    XCTAssertNil(context.weatherHumidityPercent)
  }
}


extension ChatTests {
  func testRefreshingAnOlderRunPreservesItsSavedReportAndOriginalImportOrder() throws {
    var older = makeRun()
    older.importedAt = Date(timeIntervalSince1970: 1000)
    var newer = makeRun()
    newer.importedAt = Date(timeIntervalSince1970: 2000)
    let row = try RecordedRun(older)
    let metrics = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RunCalculator.metrics(older)))
    let report = try JSONSerialization.data(withJSONObject: [
      "schemaVersion": 1, "id": older.id.uuidString, "status": "complete", "metrics": metrics,
      "explanation": ["summary": "Saved report", "insights": [], "nextRun": "Easy run"],
      "endurance": ["status": "available", "detail": "Recorded"],
      "missingData": [], "generatedAt": older.end.timeIntervalSinceReferenceDate
    ])
    row.reportData = report

    var refreshed = older
    refreshed.importedAt = Date(timeIntervalSince1970: 3000)
    refreshed.recordedAverageHeartRate = 145
    XCTAssertFalse(RunRevision.hasSameAnalysisData(older, refreshed))
    try row.update(refreshed)

    let stored = try XCTUnwrap(row.run)
    XCTAssertEqual(stored.importedAt, refreshed.importedAt)
    XCTAssertEqual(stored.firstImportedAt, older.importedAt)
    XCTAssertEqual(row.reportData, report)
    XCTAssertEqual(row.report?.explanation.summary, "Saved report")
    let snapshot = RunAnalyticsSnapshot(runs: [stored, newer])
    XCTAssertEqual(ChatRunContext.make(snapshot: snapshot, units: .metric).runID, newer.id)

    refreshed.importedAt = Date(timeIntervalSince1970: 4000)
    try row.update(refreshed)
    XCTAssertEqual(row.run?.firstImportedAt, older.importedAt)
  }

  func testNewChatDefaultsToLastImportedRunAndExplicitHistoryChoiceDoesNotFallBack() throws {
    var newestWorkout = makeRun(distance: 5000)
    newestWorkout.importedAt = Date(timeIntervalSince1970: 2000)
    var lastImported = makeRun(distance: 10000, seconds: 3600)
    lastImported.start = newestWorkout.start.addingTimeInterval(-86400)
    lastImported.end = lastImported.start.addingTimeInterval(3600)
    lastImported.importedAt = Date(timeIntervalSince1970: 3000)
    let snapshot = RunAnalyticsSnapshot(runs: [newestWorkout, lastImported])
    XCTAssertEqual(snapshot.runs.first?.id, newestWorkout.id)
    XCTAssertEqual(ChatRunContext.make(snapshot: snapshot, units: .metric).runID, lastImported.id)
    let selected = try XCTUnwrap(ChatRunContext.make(snapshot: snapshot,
      runID: newestWorkout.id, units: .imperial))
    XCTAssertEqual(selected.runID, newestWorkout.id)
    XCTAssertEqual(selected.distanceMeters, 5000)
    XCTAssertEqual(selected.units, .imperial)
    XCTAssertNil(ChatRunContext.make(snapshot: snapshot, runID: UUID(), units: .metric))
  }

  func testSelectingHistoryStartsSeparateChatPreservesDraftAndRestoresFrozenWorkout() async throws {
    let store = try container()
    let service = ControlledChatService()
    let preferences = defaults()
    let model = ChatModel(service: service, defaults: preferences)
    model.configure(context: store.mainContext)
    let firstContext = summary()
    model.draft = "Analyze my performance"
    model.send(context: firstContext)
    await waitFor { service.requests.count == 1 }
    let first = try XCTUnwrap(model.conversation)
    model.draft = "Keep this draft for the first run"
    let selected = summary(units: .imperial)
    model.newChat(context: selected)
    XCTAssertNil(model.conversation)
    XCTAssertEqual(model.selectedContext, selected)
    XCTAssertTrue(model.messages.isEmpty)
    XCTAssertEqual(first.runContext, firstContext)
    XCTAssertEqual(first.draftText, "Keep this draft for the first run")
    model.draft = "Analyze the selected history run"
    model.send(context: firstContext)
    await waitFor { service.requests.count == 2 }
    let second = try XCTUnwrap(model.conversation)
    XCTAssertEqual(service.requests[1].context, selected)
    XCTAssertEqual(second.runContext, selected)
    XCTAssertNil(model.selectedContext)
    model.stop()
    let reopened = ChatModel(service: service, defaults: preferences)
    reopened.configure(context: store.mainContext)
    XCTAssertEqual(reopened.currentContext, selected)
    XCTAssertEqual(reopened.conversation?.id, second.id)
    reopened.select(first)
    XCTAssertEqual(reopened.currentContext, firstContext)
    XCTAssertEqual(reopened.draft, "Keep this draft for the first run")
    reopened.newChat()
    XCTAssertNil(reopened.selectedContext)
    XCTAssertNil(reopened.currentContext)
    XCTAssertEqual(try store.mainContext.fetch(FetchDescriptor<ChatConversation>()).count, 2)
    reopened.newChat(context: selected)
    reopened.clearLocalData()
    XCTAssertNil(reopened.selectedContext)
  }
}

extension LiveChatModelTests {
  func testSelectedHistoryWorkoutAndZonesAreIncludedInFirstLiveRequest() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    var selected = ChatRunContext(isSample: false, date: Date(timeIntervalSince1970: 1000), runID: UUID(),
      distanceMeters: 8000, movingSeconds: 2400, averagePaceSecondsPerKm: 300,
      averageHeartRate: 145, pacingVariation: nil, unitRaw: "metric", language: .english)
    selected.heartRateZones = [ChatHeartRateZone(zone: 3, lowerBoundBpm: 133, upperBoundBpm: 152, seconds: 1800)]
    selected.belowZoneOneSeconds = 60
    selected.heartRateCoverage = 0.9
    model.newChat(context: selected)
    model.draft = "How much time did I spend in zone 3?"
    model.send(context: nil)
    await settle { service.requests.count == 1 }
    XCTAssertEqual(service.requests[0].input.workout, selected)
    XCTAssertEqual(model.currentContext, selected)
    model.stop()
    var changedSettings = selected
    changedSettings.elapsedSeconds = 2500
    changedSettings.heartRateZones = [ChatHeartRateZone(zone: 2, lowerBoundBpm: 120, upperBoundBpm: 140, seconds: 1600)]
    changedSettings.belowZoneOneSeconds = 200
    changedSettings.heartRateCoverage = 0.8
    XCTAssertTrue(model.upgradeAttachedWorkout(changedSettings))
    XCTAssertEqual(model.currentContext?.heartRateZones, selected.heartRateZones)
    XCTAssertEqual(model.currentContext?.belowZoneOneSeconds, selected.belowZoneOneSeconds)
    XCTAssertEqual(model.currentContext?.heartRateCoverage, selected.heartRateCoverage)
    XCTAssertEqual(model.currentContext?.elapsedSeconds, 2500)
    model.newChat(context: selected)
    model.bindSession(uid: "runner-b", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    XCTAssertNil(model.selectedContext)
  }
}


private func recordedChatZoneFixture(count: Int = 5,
  source: RecordedHeartRateZones.Source = .system) -> RecordedHeartRateZones {
  RecordedHeartRateZones(source: source, zones: (0..<count).map { index in
    RecordedHeartRateZone(index: index + 1,
      lowerBoundBpm: index == 0 ? nil : Double(80 + (index - 1) * 20),
      upperBoundBpm: index == count - 1 ? nil : Double(80 + index * 20),
      seconds: Double(index + 1) * 30.125)
  })
}

extension ChatTests {
  func testAppleRecordedZonesAreAvailableWithoutManualSettingsAndOverrideCalculatedZones() throws {
    var run = makeRun()
    run.recordedHeartRateZones = recordedChatZoneFixture()
    let imported = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric)
    XCTAssertEqual(imported.heartRateZoneSource, "appleSystem")
    XCTAssertTrue(imported.hasRecordedHeartRateZones)
    XCTAssertEqual(imported.heartRateZones?.count, 5)
    XCTAssertNil(imported.heartRateZones?.first?.lowerBoundBpm)
    XCTAssertNil(imported.heartRateZones?.last?.upperBoundBpm)
    XCTAssertEqual(imported.heartRateZones?.first?.seconds, 30.125)
    XCTAssertNil(imported.belowZoneOneSeconds)
    // Imported zone time is available even without readable raw pulse samples.
    XCTAssertEqual(imported.heartRateCoverage, 0)
    let configured = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric,
      zones: HeartRateZones(maximum: 210))
    XCTAssertEqual(configured.heartRateZones, imported.heartRateZones)
    XCTAssertEqual(configured.heartRateZoneSource, imported.heartRateZoneSource)
  }

  func testAppleZoneCountsSourcesAndOpenBoundsSurviveChatEncoding() throws {
    for count in [3, 5, 9] {
      for (source, expected) in [(RecordedHeartRateZones.Source.system, "appleSystem"),
        (.user, "appleUser"), (.app, "appleApp")] {
        var run = makeRun()
        run.recordedHeartRateZones = recordedChatZoneFixture(count: count, source: source)
        let context = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .imperial)
        XCTAssertEqual(context.heartRateZoneSource, expected)
        XCTAssertEqual(context.heartRateZones?.map(\.zone), Array(1...count))
        let payload = try JSONEncoder().encode(context)
        XCTAssertEqual(try JSONDecoder().decode(ChatRunContext.self, from: payload), context)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(json["heartRateZoneSource"] as? String, expected)
        let zones = try XCTUnwrap(json["heartRateZones"] as? [[String: Any]])
        XCTAssertNil(zones.first?["lowerBoundBpm"])
        XCTAssertNil(zones.last?["upperBoundBpm"])
        XCTAssertNil(json["belowZoneOneSeconds"])
      }
    }
  }

  func testLegacyCalculatedZonesStillDecodeAndInvalidRecordedGroupUsesExplicitFallback() throws {
    let legacy: [String: Any] = ["isSample": false, "date": 1000, "unitRaw": "metric", "language": "en",
      "heartRateZones": [["zone": 3, "lowerBoundBpm": 133, "upperBoundBpm": 152, "seconds": 100]]]
    let old = try JSONDecoder().decode(ChatRunContext.self,
      from: JSONSerialization.data(withJSONObject: legacy))
    XCTAssertNil(old.heartRateZoneSource)
    XCTAssertFalse(old.hasRecordedHeartRateZones)
    XCTAssertEqual(old.heartRateZones?.first?.lowerBoundBpm, 133)
    var run = makeRun()
    run.recordedHeartRateZones = recordedChatZoneFixture(count: 2)
    run.heartRate = (0..<150).map {
      TimedValue(start: run.start.addingTimeInterval(Double($0) * 10), value: 140)
    }
    let fallback = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric,
      zones: HeartRateZones(maximum: 190))
    XCTAssertEqual(fallback.heartRateZoneSource, "runnerCalculated")
    XCTAssertEqual(fallback.heartRateZones?.count, 5)
    XCTAssertFalse(fallback.hasRecordedHeartRateZones)
    let unavailable = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .metric)
    XCTAssertNil(unavailable.heartRateZones)
    XCTAssertNil(unavailable.heartRateZoneSource)
  }
}

extension LiveChatModelTests {
  func testPendingHistoryChoiceReceivesAppleBackfillBeforeItsFirstLiveSend() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    let start = Date(timeIntervalSince1970: 1000)
    var run = RunData(start: start, end: start.addingTimeInterval(1500), duration: 1500, distanceMeters: 5000, source: "Fixture Apple Watch")
    let old = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .imperial)
    model.newChat(context: old)
    let another = ChatRunContext(isSample: false, date: start, runID: UUID(), distanceMeters: 10000,
      movingSeconds: 3000, averagePaceSecondsPerKm: 300, averageHeartRate: nil,
      pacingVariation: nil, unitRaw: "imperial", language: .english, elapsedSeconds: 3000)
    XCTAssertFalse(model.upgradeSelectedWorkout(another))
    run.recordedHeartRateZones = recordedChatZoneFixture(count: 9, source: .user)
    let enriched = ChatRunContext.make(snapshot: RunAnalyticsSnapshot(runs: [run]), units: .imperial)
    model.draft = "Explain the zones for the history workout I chose."
    // This covers the tap/send race before the view's asynchronous refresh task.
    model.send(context: enriched)
    await settle { service.requests.count == 1 }
    let sent = try XCTUnwrap(service.requests.first?.input.workout)
    XCTAssertEqual(sent.runID, old.runID)
    XCTAssertEqual(sent.units, .imperial)
    XCTAssertEqual(sent.heartRateZoneSource, "appleUser")
    XCTAssertEqual(sent.heartRateZones?.count, 9)
    XCTAssertNil(sent.heartRateZones?.first?.lowerBoundBpm)
    XCTAssertEqual(model.currentContext, enriched)
    XCTAssertNil(model.selectedContext)
    model.stop()
  }

  func testRecordedZoneUpgradePreservesHistoricalBoundsAndImmutableRetryPayload() async throws {
    let (store, service, model) = try setup()
    _ = store
    model.bindSession(uid: "runner-a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion)
    var old = ChatRunContext(isSample: false, date: Date(timeIntervalSince1970: 1000), runID: UUID(),
      distanceMeters: 5000, movingSeconds: 1500, averagePaceSecondsPerKm: 300,
      averageHeartRate: 140, pacingVariation: nil, unitRaw: "metric", language: .english,
      elapsedSeconds: 1500)
    old.heartRateZones = [ChatHeartRateZone(zone: 3, lowerBoundBpm: 133, upperBoundBpm: 152, seconds: 1000)]
    old.belowZoneOneSeconds = 60
    old.heartRateCoverage = 0.9
    model.draft = "Explain the heart-rate zones in this run."
    model.send(context: old)
    await settle { service.requests.count == 1 }
    let first = service.requests[0].input
    let originalBytes = try XCTUnwrap(model.messages.last?.requestData)
    service.requests[0].continuation.finish(throwing: URLError(.networkConnectionLost))
    await settle { !model.isGenerating }
    var imported = old
    imported.heartRateZoneSource = "appleSystem"
    imported.heartRateZones = recordedChatZoneFixture().zones.map {
      ChatHeartRateZone(zone: $0.index, lowerBoundBpm: $0.lowerBoundBpm,
        upperBoundBpm: $0.upperBoundBpm, seconds: $0.seconds)
    }
    imported.belowZoneOneSeconds = nil
    imported.heartRateCoverage = 0.65
    XCTAssertTrue(model.upgradeAttachedWorkout(imported))
    XCTAssertEqual(model.currentContext, imported)
    XCTAssertEqual(model.messages.last?.requestData, originalBytes)
    model.retry()
    await settle { service.requests.count == 2 }
    XCTAssertEqual(service.requests[1].input.requestId, first.requestId)
    XCTAssertEqual(service.requests[1].input.workout, old)
    XCTAssertEqual(model.messages.last?.requestData, originalBytes)
    service.requests[1].continuation.yield(.chunk("Your workout is ready to review."))
    service.requests[1].continuation.finish()
    await settle { !model.isGenerating }
    var unavailableRefresh = old
    unavailableRefresh.heartRateZoneSource = "runnerCalculated"
    unavailableRefresh.heartRateCoverage = 0.4
    XCTAssertTrue(model.upgradeAttachedWorkout(unavailableRefresh))
    XCTAssertEqual(model.currentContext?.heartRateZones, imported.heartRateZones)
    XCTAssertEqual(model.currentContext?.heartRateZoneSource, "appleSystem")
    XCTAssertNil(model.currentContext?.belowZoneOneSeconds)
    XCTAssertEqual(model.currentContext?.heartRateCoverage, 0.4)
    var changedRecorded = imported
    changedRecorded.heartRateZoneSource = "appleUser"
    changedRecorded.heartRateZones = recordedChatZoneFixture(count: 3, source: .user).zones.map {
      ChatHeartRateZone(zone: $0.index, lowerBoundBpm: $0.lowerBoundBpm,
        upperBoundBpm: $0.upperBoundBpm, seconds: $0.seconds)
    }
    changedRecorded.heartRateCoverage = 0.4
    XCTAssertFalse(model.upgradeAttachedWorkout(changedRecorded))
    model.draft = "How much time is recorded in each zone?"
    model.send(context: old)
    await settle { service.requests.count == 3 }
    XCTAssertEqual(service.requests[2].input.workout?.heartRateZones, imported.heartRateZones)
    XCTAssertEqual(service.requests[2].input.workout?.heartRateZoneSource, "appleSystem")
    model.stop()
  }
}

@MainActor private final class TestChatPurchaseAccess: ChatPurchaseAccess {
  var ownerID: String? = "pro.a"
  var proofJWS: String? = "test-proof"
  var isSandboxPurchase: Bool? = false
  var isPro: Bool { proofJWS != nil }
  func rejectProof(_ jws: String) async { if proofJWS == jws { proofJWS = nil } }
}

@MainActor private final class ControlledProChat: ProChatServicing {
  let isLive = true
  weak var store: (any ChatPurchaseAccess)?
  let live = ControlledLiveChatService()
  var deleted: [String?] = []
  func clearReceipts(owner: String?) { deleted.append(owner) }
  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    live.stream(prompt: prompt, context: context)
  }
  func stream(request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    live.stream(request: request)
  }
}

extension LiveChatModelTests {
  func testStoreKitOwnerCanChatWithoutRunnerLoginAndExpiryPreservesReadOnlyAccess() async throws {
    let (storage, _, _) = try setup()
    let suite = "RunnerProChatTests." + UUID().uuidString
    defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let pro = TestChatPurchaseAccess()
    let service = ControlledProChat()
    let model = ChatModel(service: service, defaults: defaults)
    let profiles = ChatProfileStore(defaults: defaults)
    model.configure(context: storage.mainContext)
    model.bindStore(pro, profileStore: profiles, legacyUID: nil)
    XCTAssertFalse(model.hasSessionAccess)
    profiles.save(profile: profile)
    profiles.acceptConsent()
    model.bindStore(pro, profileStore: profiles, legacyUID: nil)
    XCTAssertTrue(model.hasSessionAccess)
    model.draft = "Explain easy pace."
    model.send(context: nil)
    await settle { service.live.requests.count == 1 }
    let saved = try XCTUnwrap(model.conversation)
    service.live.requests[0].continuation.finish(throwing: URLError(.timedOut))
    await settle { !model.isGenerating }
    pro.proofJWS = nil
    XCTAssertFalse(model.hasSessionAccess)
    model.bindStore(pro, profileStore: profiles, legacyUID: nil)
    XCTAssertTrue(model.isReadOnly)
    XCTAssertTrue(model.hasSavedChats)
    model.retry()
    model.draft = "Should not send."
    model.send(context: nil)
    XCTAssertEqual(saved.draftText, "")
    XCTAssertEqual(service.live.requests.count, 1)

    pro.ownerID = "pro.b"
    model.bindStore(pro, profileStore: profiles, legacyUID: nil)
    XCTAssertFalse(model.canView(saved))
    XCTAssertFalse(model.hasSavedChats)
    XCTAssertNil(profiles.profile)
    XCTAssertNil(model.conversation)
    XCTAssertTrue(model.draft.isEmpty)
    pro.ownerID = "pro.a"
    model.bindStore(pro, profileStore: profiles, legacyUID: nil)
    XCTAssertTrue(profiles.isReady)
    XCTAssertTrue(model.canView(saved))
    model.delete(saved)
    XCTAssertFalse(model.hasSavedChats)
    profiles.withdrawConsent()
    profiles.clearLocalData()
    XCTAssertEqual(service.deleted, ["pro.a", "pro.a", nil])
  }

  func testOldCloudConversationRequiresMatchingLegacyOwnerAndNeverBecomesWritable() throws {
    let (storage, service, model) = try setup()
    let saved = ChatConversation(title: "Existing chat", ownerUID: "old-account", modeRaw: "live")
    storage.mainContext.insert(saved)
    try storage.mainContext.save()
    func bind(_ oldAccount: String?) {
      model.bindSession(uid: "pro.a", profile: profile, consentVersion: RunnerChatProfile.currentConsentVersion,
        legacyUID: oldAccount, subscribed: true)
    }
    bind(nil)
    XCTAssertFalse(model.canView(saved))
    bind("another-account")
    XCTAssertFalse(model.canView(saved))
    bind("old-account")
    model.select(saved)
    XCTAssertTrue(model.isReadOnly)
    model.draft = "Do not change the saved draft"
    model.send(context: nil)
    XCTAssertTrue(service.requests.isEmpty)
    XCTAssertTrue(saved.draftText.isEmpty)
    bind(nil)
    XCTAssertFalse(model.hasSavedChats)
    XCTAssertNil(model.conversation)
    XCTAssertTrue(model.draft.isEmpty)
  }
}

extension LiveChatModelTests {
  func testPurchaseProofAndEnvironmentMustComeFromCurrentVerifiedOwner() {
    let store = TestChatPurchaseAccess()
    XCTAssertEqual(store.chatAuthorization(for: "pro.a")?.environment, .production)
    store.isSandboxPurchase = true
    XCTAssertEqual(store.chatAuthorization(for: "pro.a")?.environment, .sandbox)
    XCTAssertNil(store.chatAuthorization(for: "pro.b"))
    store.isSandboxPurchase = nil
    XCTAssertNil(store.chatAuthorization(for: "pro.a"))
    store.isSandboxPurchase = false
    store.proofJWS = ""
    XCTAssertNil(store.chatAuthorization(for: "pro.a"))
  }

  func testSandboxConfigurationCannotFallBackToProduction() {
    let production = "https://chat.example.test"
    let sandbox = "https://sandbox.example.test"
    var config = ["CHAT_API_BASE_URL": production]
    XCTAssertNil(ChatServiceEnvironment.sandbox.baseURL(in: config))
    config["CHAT_SANDBOX_API_BASE_URL"] = sandbox
    XCTAssertEqual(ChatServiceEnvironment.sandbox.baseURL(in: config)?.absoluteString, sandbox)
    XCTAssertEqual(ChatServiceEnvironment.production.baseURL(in: config)?.absoluteString, production)

    for bad in ["", production, "https://CHAT.example.test./alternate", "http://sandbox.example.test",
                "https://user:pass@sandbox.example.test", sandbox + "?query", sandbox + "#fragment"] {
      config["CHAT_SANDBOX_API_BASE_URL"] = bad
      XCTAssertNil(ChatServiceEnvironment.sandbox.baseURL(in: config))
      XCTAssertEqual(ChatServiceEnvironment.production.baseURL(in: config)?.absoluteString, production)
    }
  }
}
