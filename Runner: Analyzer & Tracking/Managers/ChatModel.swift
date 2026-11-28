import Combine
import Foundation
import RunCore
import SwiftData

@MainActor final class ChatModel: ObservableObject {
  @Published var draft = "" {
    didSet {
      guard !restoringDraft, oldValue != draft, let conversation else { return }
      conversation.draftText = draft
      _ = persist()
    }
  }
  @Published private(set) var conversation: ChatConversation?
  @Published private(set) var selectedContext: ChatRunContext?
  @Published private(set) var isGenerating = false
  @Published private(set) var error: String?

  private let service: any ChatServicing
  private let defaults: UserDefaults
  private let now: () -> Date
  private let saveStore: (ModelContext) throws -> Void
  private var storeContext: ModelContext?
  private var generation = 0
  private var task: Task<Void, Never>?
  private var activeAssistant: ChatMessage?
  private var restoringDraft = false
  private var lastPersist = Date.distantPast
  @Published private(set) var sessionUID: String?
  private var sessionProfile: RunnerChatProfile?
  private var sessionConsent: String?
  var isLive: Bool { service.isLive }
  var isReadOnly: Bool { isLive && conversation?.modeRaw == "legacyDemo" }
  var hasSessionAccess: Bool {
    !isLive || (sessionUID != nil && sessionProfile?.isValid == true
      && sessionConsent == RunnerChatProfile.currentConsentVersion)
  }
  private var selectedKey: String? {
    isLive ? sessionUID.map { "runnerChat.\($0).selectedConversation" } : "runnerChat.selectedConversation"
  }

  func canView(_ chat: ChatConversation) -> Bool {
    !isLive || chat.modeRaw == "legacyDemo" || (sessionUID != nil && chat.ownerUID == sessionUID)
  }

  /// Session changes are explicit and never inferred from a temporary transport error.
  func bindSession(uid: String?, profile: RunnerChatProfile?, consentVersion: String?) {
    guard isLive else { return }
    let identityChanged = sessionUID != uid
    let permissionChanged = sessionConsent != consentVersion || sessionProfile != profile
    if identityChanged || permissionChanged { stop() }
    sessionUID = uid
    sessionProfile = profile
    sessionConsent = consentVersion
    if identityChanged {
      selectedContext = nil
      conversation = nil
      setDraft("")
      error = nil
      restoreSelection()
    }
    objectWillChange.send()
  }

  init(
    service: (any ChatServicing)? = nil, defaults: UserDefaults = .standard,
    now: @escaping () -> Date = Date.init,
    save: @escaping (ModelContext) throws -> Void = { try $0.save() }
  ) {
    self.service = service ?? MockChatService()
    self.defaults = defaults
    self.now = now
    saveStore = save
  }

  var currentContext: ChatRunContext? { conversation?.runContext }
  /// Refresh the same attached run when newly authorized measurements arrive.
  /// This never switches workouts or rewrites saved retry payloads/active generations.
  @discardableResult func upgradeAttachedWorkout(_ enriched: ChatRunContext) -> Bool {
    guard !isGenerating, !isReadOnly, hasSessionAccess, let conversation,
      let previous = conversation.runContext,
      !previous.isSample, !enriched.isSample, previous.runID != nil,
      previous.runID == enriched.runID, enriched.elapsedSeconds != nil,
      canView(conversation)
    else { return false }
    let updated = enriched.preservingWorkoutZones(from: previous)
    guard previous != updated else { return false }
    let original = conversation.contextData
    do { conversation.contextData = try JSONEncoder().encode(updated) }
    catch { return false }
    guard persist() else { conversation.contextData = original; return false }
    objectWillChange.send()
    return true
  }

  /// A history choice can receive a backfill before its first message is sent.
  /// Only refresh that same run, never replace the choice with the latest import.
  @discardableResult func upgradeSelectedWorkout(_ enriched: ChatRunContext) -> Bool {
    guard conversation == nil, !isGenerating, !isReadOnly, hasSessionAccess,
      let previous = selectedContext, !previous.isSample, !enriched.isSample,
      previous.runID != nil, previous.runID == enriched.runID, enriched.elapsedSeconds != nil
    else { return false }
    let updated = enriched.preservingWorkoutZones(from: previous)
    guard updated != previous else { return false }
    selectedContext = updated
    return true
  }

  var messages: [ChatMessage] {
    (conversation?.messages ?? []).sorted {
      if $0.position != $1.position { return $0.position < $1.position }
      if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
      return $0.id.uuidString < $1.id.uuidString
    }
  }

  func configure(context: ModelContext) {
    guard storeContext !== context else { return }
    stop()
    storeContext = context
    do {
      let savedMessages = try context.fetch(FetchDescriptor<ChatMessage>())
      for message in savedMessages where !message.isUser && [.preparing, .streaming].contains(message.status) {
        message.status = .stopped
      }
      try saveStore(context)
      error = nil
      restoreSelection()
    } catch {
      self.error = "Chat.error.storage".localized
    }
  }

  func send(context requested: ChatRunContext?) {
    guard !isGenerating else { return }
    if let requested { upgradeSelectedWorkout(requested) }
    let requested = conversation == nil ? selectedContext ?? requested : currentContext
    let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { return }
    guard prompt.count <= 2000 else {
      error = "Chat.error.promptTooLong".localized
      return
    }
    guard let storeContext, isLive || requested != nil else {
      error = "Chat.error.notReady".localized
      return
    }
    guard !isLive || requested?.isSample != true else {
      error = "Chat.error.contextUnavailable".localized
      return
    }
    guard hasSessionAccess else {
      error = sessionUID == nil ? "Chat.error.authentication".localized
        : (sessionProfile?.isValid != true ? "Chat.error.profileRequired".localized : "Chat.error.consentRequired".localized)
      return
    }
    guard !isReadOnly else { error = "Chat.error.readOnly".localized; return }
    if isLive, let profile = sessionProfile, let uid = sessionUID {
      let preflight = ChatRequest(
        ownerUID: uid, conversationId: conversation?.id ?? UUID(), requestId: UUID(), prompt: prompt,
        history: [], profile: profile, workout: conversation != nil ? conversation?.runContext : requested,
        language: .current, consentVersion: RunnerChatProfile.currentConsentVersion)
      do {
        guard try encode(preflight.boundedForTransport()).count <= ChatRequest.maximumEncodedBytes else {
          error = "Chat.error.inputTooLong".localized
          return
        }
      } catch { self.error = "Chat.error.inputTooLong".localized; return }
    }
    error = nil
    let chat: ChatConversation
    if let conversation {
      guard (isLive || conversation.runContext != nil), conversation.modelContext != nil,
        !isLive || (conversation.modeRaw == "live" && conversation.ownerUID == sessionUID)
      else {
        error = "Chat.error.contextUnavailable".localized
        return
      }
      chat = conversation
    } else {
      do {
        chat = ChatConversation(
          title: String(prompt.prefix(80)), createdAt: now(),
          contextData: try requested.map { try JSONEncoder().encode($0) },
          ownerUID: isLive ? sessionUID : nil, modeRaw: isLive ? "live" : "legacyDemo")
      } catch {
        self.error = "Chat.error.storage".localized
        return
      }
      storeContext.insert(chat)
      conversation = chat
      selectedContext = nil
      if let selectedKey { defaults.set(chat.id.uuidString, forKey: selectedKey) }
    }
    let position = (chat.messages.map(\.position).max() ?? -1) + 1
    let user = ChatMessage(role: .user, text: prompt, createdAt: now(), position: position)
    let assistant = ChatMessage(
      role: .assistant, createdAt: now(), position: position + 1, status: .preparing)
    storeContext.insert(user)
    storeContext.insert(assistant)
    chat.messages.append(contentsOf: [user, assistant])
    user.conversation = chat
    assistant.conversation = chat
    chat.updatedAt = now()
    chat.draftText = ""
    setDraft("")
    guard persist() else {
      assistant.status = .failed
      objectWillChange.send()
      return
    }
    begin(prompt: prompt, assistant: assistant, chat: chat)
  }

  func retry() {
    guard !isGenerating, hasSessionAccess, !isReadOnly, let chat = conversation,
      isLive || chat.runContext != nil,
      let assistant = messages.last, !assistant.isUser,
      [.stopped, .failed].contains(assistant.status),
      let user = messages.last(where: { $0.isUser && $0.position < assistant.position })
    else { return }
    error = nil
    assistant.text = ""
    assistant.status = .preparing
    chat.updatedAt = now()
    objectWillChange.send()
    guard persist() else { assistant.status = .failed; return }
    begin(prompt: user.text, assistant: assistant, chat: chat)
  }

  func stop() {
    generation += 1
    task?.cancel()
    task = nil
    isGenerating = false
    if let activeAssistant, activeAssistant.modelContext != nil,
      [.preparing, .streaming].contains(activeAssistant.status)
    {
      activeAssistant.status = .stopped
      conversation?.updatedAt = now()
      _ = persist()
    }
    activeAssistant = nil
    objectWillChange.send()
  }

  func select(_ selected: ChatConversation) {
    guard conversation?.id != selected.id, canView(selected) else { return }
    stop()
    error = nil
    restore(selected)
  }

  /// Start a separate conversation; existing messages and drafts retain their workout.
  /// A nil selection returns the next chat to the latest imported run.
  func newChat(context: ChatRunContext? = nil) {
    stop()
    error = nil
    restore(nil)
    selectedContext = context
  }

  func delete(_ selected: ChatConversation) {
    guard let storeContext, canView(selected) else { error = "Chat.error.storage".localized; return }
    if conversation?.id == selected.id { newChat() }
    storeContext.delete(selected)
    _ = persist()
  }

  /// The caller deletes persisted entities immediately after invalidating every live reference.
  func resetForDataDeletion() {
    generation += 1
    task?.cancel()
    task = nil
    activeAssistant = nil
    isGenerating = false
    selectedContext = nil
    conversation = nil
    setDraft("")
    if let selectedKey { defaults.set("", forKey: selectedKey) }
    error = nil
  }

  // Alias for the app's clear-local-data coordinator.
  func clearLocalData() {
    resetForDataDeletion()
    for key in defaults.dictionaryRepresentation().keys
      where key.hasPrefix("runnerChat.") && key.hasSuffix(".selectedConversation")
    { defaults.removeObject(forKey: key) }
    defaults.removeObject(forKey: "runnerChat.selectedConversation")
    if isLive { sessionProfile = nil; sessionConsent = nil }
  }

  /// Called only after successful cloud account deletion; unrelated local accounts are preserved.
  func deleteAccountData(uid: String) throws {
    guard let storeContext else { throw ChatServiceError.unavailable }
    if sessionUID == uid { resetForDataDeletion(); sessionProfile = nil; sessionConsent = nil }
    let chats = try storeContext.fetch(FetchDescriptor<ChatConversation>())
    for chat in chats where chat.modeRaw == "live" && chat.ownerUID == uid { storeContext.delete(chat) }
    try saveStore(storeContext)
    defaults.removeObject(forKey: "runnerChat.\(uid).selectedConversation")
  }

  private func restore(_ selected: ChatConversation?) {
    selectedContext = nil
    conversation = selected
    setDraft(selected?.draftText ?? "")
    if let selectedKey { defaults.set(selected?.id.uuidString ?? "", forKey: selectedKey) }
  }

  private func restoreSelection() {
    guard let storeContext else { return }
    guard !isLive || sessionUID != nil else { restore(nil); return }
    do {
      let chats = try storeContext.fetch(FetchDescriptor<ChatConversation>()).sorted {
        if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
        return $0.id.uuidString < $1.id.uuidString
      }
      let selected = selectedKey.flatMap { defaults.string(forKey: $0) }
      let visible = chats.filter(canView)
      let restored = selected == "" ? nil : visible.first(where: { $0.id.uuidString == selected })
        ?? visible.first(where: { !isLive || $0.modeRaw == "live" })
      restore(restored)
    } catch { self.error = "Chat.error.storage".localized }
  }

  private func liveRequest(prompt: String, assistant: ChatMessage, chat: ChatConversation) throws -> ChatRequest {
    guard let uid = sessionUID, let profile = sessionProfile, profile.isValid,
      sessionConsent == RunnerChatProfile.currentConsentVersion, chat.ownerUID == uid
    else { throw ChatServiceError.authentication }
    if let saved = assistant.requestData {
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      var request = try decoder.decode(ChatRequest.self, from: saved)
      guard request.conversationId == chat.id, request.prompt == prompt else {
        throw ChatServiceError.invalidResponse
      }
      request.ownerUID = uid
      return request
    }
    var history: [ChatHistoryMessage] = []
    var characters = 0
    for message in messages.filter({ $0.position < assistant.position - 1 }).reversed() {
      guard message.status == .completed, !message.text.isEmpty else { continue }
      guard characters + message.text.count <= 12_000, history.count < 12 else { break }
      history.append(ChatHistoryMessage(role: message.isUser ? .user : .assistant, text: message.text))
      characters += message.text.count
    }
    var request = ChatRequest(
      ownerUID: uid, conversationId: chat.id, requestId: UUID(), prompt: prompt,
      history: Array(history.reversed()), profile: profile, workout: chat.runContext,
      language: chat.runContext?.language ?? .current, consentVersion: RunnerChatProfile.currentConsentVersion)
    request = try request.boundedForTransport()
    let encoded = try encode(request)
    assistant.requestData = encoded
    guard persist() else { throw ChatServiceError.unavailable }
    return request
  }

  private func encode(_ request: ChatRequest) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(request)
  }

  private func setDraft(_ value: String) {
    restoringDraft = true
    draft = value
    restoringDraft = false
  }

  @discardableResult private func persist() -> Bool {
    guard let storeContext else { error = "Chat.error.storage".localized; return false }
    do {
      try saveStore(storeContext)
      lastPersist = now()
      return true
    } catch {
      self.error = "Chat.error.storage".localized
      return false
    }
  }

  private func begin(prompt: String, assistant: ChatMessage, chat: ChatConversation) {
    let frozen = chat.runContext
    guard isLive || frozen != nil else { error = "Chat.error.contextUnavailable".localized; return }
    let request: ChatRequest?
    do {
      request = isLive ? try liveRequest(prompt: prompt, assistant: assistant, chat: chat) : nil
    } catch {
      assistant.status = .failed
      self.error = (error as? ChatServiceError)?.errorDescription ?? "Chat.error.responseFailed".localized
      _ = persist()
      objectWillChange.send()
      return
    }
    let expectedUID = sessionUID
    generation += 1
    let requestGeneration = generation
    let chatID = chat.id
    activeAssistant = assistant
    isGenerating = true
    task = Task { [weak self] in
      guard let self else { return }
      defer {
        if self.generation == requestGeneration {
          self.task = nil
          self.activeAssistant = nil
          self.isGenerating = false
          self.objectWillChange.send()
        }
      }
      do {
        let stream: AsyncThrowingStream<ChatStreamEvent, Error>
        if let request { stream = self.service.stream(request: request) }
        else if let frozen { stream = self.service.stream(prompt: prompt, context: frozen) }
        else { throw ChatServiceError.invalidResponse }
        for try await event in stream {
          guard self.generation == requestGeneration, !Task.isCancelled,
            self.conversation?.id == chatID, assistant.modelContext != nil,
            (!self.isLive || (self.sessionUID == expectedUID && self.hasSessionAccess))
          else { return }
          switch event {
          case .preparing:
            if assistant.text.isEmpty { assistant.status = .preparing }
          case .chunk(let chunk):
            guard assistant.text.count + chunk.count <= 20_000 else {
              throw ChatServiceError.responseTooLong
            }
            assistant.status = .streaming
            assistant.text += chunk
            if self.now().timeIntervalSince(self.lastPersist) >= 0.25, !self.persist() {
              assistant.status = .failed
              return
            }
          }
          self.objectWillChange.send()
        }
        guard self.generation == requestGeneration, !Task.isCancelled,
          self.conversation?.id == chatID, assistant.modelContext != nil,
            (!self.isLive || (self.sessionUID == expectedUID && self.hasSessionAccess))
        else { return }
        guard !assistant.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          throw ChatServiceError.emptyResponse
        }
        assistant.status = .completed
        chat.updatedAt = self.now()
        if !self.persist() { assistant.status = .failed }
      } catch {
        guard self.generation == requestGeneration, self.conversation?.id == chatID,
          assistant.modelContext != nil else { return }
        assistant.status = error is CancellationError ? .stopped : .failed
        // A confirmed provider failure consumed this receipt. A user retry is a fresh attempt;
        // ambiguous disconnects retain the original ID so the server can replay/deduplicate.
        if let failure = error as? ChatServiceError, case .providerFailure = failure,
          let saved = assistant.requestData
        {
          let decoder = JSONDecoder()
          decoder.dateDecodingStrategy = .iso8601
          if var retryRequest = try? decoder.decode(ChatRequest.self, from: saved) {
            retryRequest.requestId = UUID()
            assistant.requestData = try? self.encode(retryRequest)
          }
        }
        if !(error is CancellationError) {
          self.error = (error as? ChatServiceError)?.errorDescription
            ?? ((error as? URLError) != nil ? "Chat.error.offline".localized : "Chat.error.responseFailed".localized)
        }
        chat.updatedAt = self.now()
        _ = self.persist()
      }
    }
  }
}
