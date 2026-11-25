import Foundation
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
