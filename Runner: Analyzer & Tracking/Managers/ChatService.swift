import Foundation
import RunCore

enum ChatStreamEvent: Sendable {
  case preparing
  case chunk(String)
}

enum ChatServiceError: Error {
  case demoFailure, responseTooLong, emptyResponse
}

@MainActor protocol ChatServicing {
  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error>
}

/// All-build, on-device demonstration. This service never calls the authenticated AI API.
@MainActor final class MockChatService: ChatServicing {
  typealias Pause = @Sendable (UInt64) async throws -> Void
  private let preparationDelay: UInt64
  private let chunkDelay: UInt64
  private let pause: Pause
  private let scenario: String
  private var hasFailed = false

  init(
    preparationDelay: UInt64 = 600_000_000, chunkDelay: UInt64 = 60_000_000,
    scenario: String = ProcessInfo.processInfo.environment["RUNNER_CHAT_SCENARIO"] ?? "",
    pause: @escaping Pause = { try await Task.sleep(nanoseconds: $0) }
  ) {
    self.preparationDelay = preparationDelay
    self.chunkDelay = chunkDelay
    self.scenario = scenario
    self.pause = pause
  }

  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    let shouldFail = scenario == "failure" && !hasFailed
    if shouldFail { hasFailed = true }
    let preparationDelay = scenario == "slow" ? max(self.preparationDelay, 3_000_000_000) : self.preparationDelay
    let chunkDelay = self.chunkDelay
    let pause = self.pause
    let response = reply(to: ChatIntent.classify(prompt), context: context)
    let (stream, continuation) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
    let task = Task {
      do {
        continuation.yield(.preparing)
        try await pause(preparationDelay)
        try Task.checkCancellation()
        if shouldFail { throw ChatServiceError.demoFailure }
        let words = response.split(separator: " ", omittingEmptySubsequences: false)
        for start in stride(from: 0, to: words.count, by: 5) {
          try Task.checkCancellation()
          let end = min(start + 5, words.count)
          let chunk = words[start..<end].joined(separator: " ") + (end < words.count ? " " : "")
          continuation.yield(.chunk(chunk))
          if end < words.count { try await pause(chunkDelay) }
        }
        continuation.finish()
      } catch {
        continuation.finish(throwing: error)
      }
    }
    continuation.onTermination = { @Sendable _ in task.cancel() }
    return stream
  }

  private func reply(to intent: ChatIntent, context: ChatRunContext) -> String {
    let body: String
    switch intent {
    case .performance:
      body = context.format(
        "Chat.reply.performance", context.distanceText, context.durationText, context.paceText,
        context.heartRateText)
    case .improvements:
      if let variation = context.variationText {
        body = context.format("Chat.reply.improvements", variation, context.paceText)
      } else {
        body = context.format("Chat.reply.improvementsLimited", context.paceText)
      }
    case .takeaways:
      body = context.format(
        "Chat.reply.takeaways", context.distanceText, context.durationText, context.paceText,
        context.heartRateText)
    case .pace:
      body = context.averagePaceSecondsPerKm == nil
        ? "Chat.reply.paceUnavailable".localized(language: context.language)
        : context.format("Chat.reply.pace", context.paceText, context.distanceText)
    case .unsupported:
      body = "Chat.reply.unsupported".localized(language: context.language)
    }
    let source = (context.isSample ? "Chat.reply.sampleNote" : "Chat.reply.localNote")
      .localized(language: context.language)
    return intent == .unsupported ? body : "\(body)\n\n\(source)"
  }
}
