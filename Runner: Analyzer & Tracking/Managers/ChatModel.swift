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
  private let selectedKey = "runnerChat.selectedConversation"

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
      let chats = try context.fetch(
        FetchDescriptor<ChatConversation>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]))
      let selected = defaults.string(forKey: selectedKey)
      let restored = selected == "" ? nil
        : chats.first(where: { $0.id.uuidString == selected }) ?? chats.first
      restore(restored)
      error = nil
    } catch {
      self.error = "Chat.error.storage".localized
    }
  }

  func send(context requested: ChatRunContext?) {
    guard !isGenerating else { return }
    let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !prompt.isEmpty else { return }
    guard prompt.count <= 2000 else {
      error = "Chat.error.promptTooLong".localized
      return
    }
    guard let storeContext, let requested else {
      error = "Chat.error.notReady".localized
      return
    }
    error = nil
    let chat: ChatConversation
    if let conversation {
      guard conversation.runContext != nil, conversation.modelContext != nil else {
        error = "Chat.error.contextUnavailable".localized
        return
      }
      chat = conversation
    } else {
      do {
        chat = ChatConversation(
          title: String(prompt.prefix(80)), createdAt: now(),
          contextData: try JSONEncoder().encode(requested))
      } catch {
        self.error = "Chat.error.storage".localized
        return
      }
      storeContext.insert(chat)
      conversation = chat
      defaults.set(chat.id.uuidString, forKey: selectedKey)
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
    guard !isGenerating, let chat = conversation, chat.runContext != nil,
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
    guard conversation?.id != selected.id else { return }
    stop()
    error = nil
    restore(selected)
  }

  func newChat() {
    stop()
    error = nil
    restore(nil)
  }

  func delete(_ selected: ChatConversation) {
    guard let storeContext else { error = "Chat.error.storage".localized; return }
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
    conversation = nil
    setDraft("")
    defaults.set("", forKey: selectedKey)
    error = nil
  }

  // Alias for the app's clear-local-data coordinator.
  func clearLocalData() { resetForDataDeletion() }

  private func restore(_ selected: ChatConversation?) {
    conversation = selected
    setDraft(selected?.draftText ?? "")
    defaults.set(selected?.id.uuidString ?? "", forKey: selectedKey)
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
    guard let frozen = chat.runContext else { error = "Chat.error.contextUnavailable".localized; return }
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
        for try await event in self.service.stream(prompt: prompt, context: frozen) {
          guard self.generation == requestGeneration, !Task.isCancelled,
            self.conversation?.id == chatID, assistant.modelContext != nil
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
          self.conversation?.id == chatID, assistant.modelContext != nil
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
        if !(error is CancellationError) { self.error = "Chat.error.responseFailed".localized }
        chat.updatedAt = self.now()
        _ = self.persist()
      }
    }
  }
}
