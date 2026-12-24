import Foundation
import RunCore

enum ChatStreamEvent: Sendable {
  case preparing
  case chunk(String)
}

enum ChatServiceError: Error, LocalizedError {
  case demoFailure, responseTooLong, emptyResponse, authentication, notConfigured, quota, pending
  case unavailable, providerFailure, attestation, invalidResponse, consentRequired, profileRequired, readOnly, dataCleared

  case proRequired, verificationUnavailable, dailyLimit(Date), rateLimit, budget

  var errorDescription: String? {
    let key: String
    switch self {
    case .authentication: key = "Chat.error.authentication"
    case .notConfigured, .unavailable, .providerFailure: key = "Chat.error.unavailable"
    case .quota: key = "Chat.error.quota"
    case .proRequired: key = "Chat.error.proRequired"
    case .verificationUnavailable: key = "Chat.error.verification"
    case .rateLimit: key = "Chat.error.rateLimit"
    case .budget: key = "Chat.error.budget"
    case .dailyLimit(let reset):
      return "Chat.error.dailyLimit".localized(reset.formatted(date: .abbreviated, time: .shortened))
    case .pending: key = "Chat.error.pending"
    case .attestation: key = "Chat.error.attestation"
    case .consentRequired: key = "Chat.error.consentRequired"
    case .profileRequired: key = "Chat.error.profileRequired"
    case .readOnly: key = "Chat.error.readOnly"
    case .dataCleared: key = "Chat.error.dataCleared"
    case .demoFailure, .responseTooLong, .emptyResponse, .invalidResponse: key = "Chat.error.responseFailed"
    }
    return key.localized
  }
}

/// Choose a destination from the verified purchase, never from build flags,
/// a stored preference, or an unverified transaction payload.
enum ChatServiceEnvironment: String, Codable {
  case production, sandbox

  func baseURL(in config: [String: Any]) -> URL? {
    func endpoint(_ key: String) -> URL? {
      guard let value = config[key] as? String,
        let url = URL(string: value, encodingInvalidCharacters: false),
        url.scheme == "https", let host = url.host, !host.isEmpty,
        url.user == nil, url.password == nil, url.fragment == nil, url.query == nil
      else { return nil }
      return url
    }
    guard let production = endpoint("CHAT_API_BASE_URL") else { return nil }
    if self == .production { return production }
    guard let sandbox = endpoint("CHAT_SANDBOX_API_BASE_URL") else { return nil }
    let dots = CharacterSet(charactersIn: ".")
    guard sandbox.host?.lowercased().trimmingCharacters(in: dots)
      != production.host?.lowercased().trimmingCharacters(in: dots)
    else { return nil }
    return sandbox
  }
}

@MainActor protocol ChatPurchaseAccess: AnyObject {
  var ownerID: String? { get }
  var isPro: Bool { get }
  var proofJWS: String? { get }
  var isSandboxPurchase: Bool? { get }
  func rejectProof(_ jws: String) async
}

extension ChatPurchaseAccess {
  func chatAuthorization(for owner: String?) -> (proof: String, environment: ChatServiceEnvironment)? {
    guard let owner, owner == ownerID, isPro, let proof = proofJWS, !proof.isEmpty,
      let isSandboxPurchase else { return nil }
    return (proof, isSandboxPurchase ? .sandbox : .production)
  }
}

@MainActor protocol ProChatServicing: ChatServicing, AnyObject {
  var store: (any ChatPurchaseAccess)? { get set }
  func clearReceipts(owner: String?)
}

@MainActor protocol ChatServicing {
  var isLive: Bool { get }
  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error>
  func stream(request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error>
}

extension ChatServicing {
  var isLive: Bool { false }
  func stream(request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    guard let context = request.workout else {
      return AsyncThrowingStream { $0.finish(throwing: ChatServiceError.invalidResponse) }
    }
    return stream(prompt: request.prompt, context: context)
  }
}

/// Small SSE framing parser, independent of networking and Firebase for deterministic tests.
struct ChatSSEParser {
  struct Frame { let event: String; let data: Data }
  private var event = "message"
  private var lines: [String] = []
  private var byteCount = 0

  mutating func receive(_ line: String) throws -> Frame? {
    guard line.utf8.count <= 65_536 else { throw ChatServiceError.invalidResponse }
    if line.isEmpty {
      defer { event = "message"; lines = []; byteCount = 0 }
      guard !lines.isEmpty else { return nil }
      return Frame(event: event, data: Data(lines.joined(separator: "\n").utf8))
    }
    if line.hasPrefix(":") { return nil }
    let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let field = String(pieces[0])
    var value = pieces.count > 1 ? String(pieces[1]) : ""
    if value.hasPrefix(" ") { value.removeFirst() }
    if field == "event" { event = value }
    if field == "data" {
      byteCount += value.utf8.count
      guard byteCount <= 65_536 else { throw ChatServiceError.invalidResponse }
      lines.append(value)
    }
    return nil
  }
}



/// Foundation's AsyncBytes.lines discards empty lines. Parse raw bytes so SSE's blank-line
/// delimiters survive, including when a UTF-8 scalar or CRLF pair spans network chunks.
struct ChatSSEDecoder {
  private var line = Data()
  private var afterCarriageReturn = false
  private var parser = ChatSSEParser()

  mutating func receive(_ byte: UInt8) throws -> ChatSSEParser.Frame? {
    if byte == 10 && afterCarriageReturn {
      afterCarriageReturn = false
      return nil
    }
    if byte == 13 {
      afterCarriageReturn = true
      return try finishLine()
    }
    afterCarriageReturn = false
    if byte == 10 { return try finishLine() }
    guard line.count < 65_536 else { throw ChatServiceError.invalidResponse }
    line.append(byte)
    return nil
  }

  private mutating func finishLine() throws -> ChatSSEParser.Frame? {
    guard let text = String(data: line, encoding: .utf8) else {
      throw ChatServiceError.invalidResponse
    }
    line.removeAll(keepingCapacity: true)
    return try parser.receive(text)
  }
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


#if DEBUG
/// Opt-in setup UI fixture: exercises live gates while keeping every request on this device.
@MainActor final class FixtureSetupChatService: ChatServicing {
  let isLive = true
  private let mock = MockChatService(preparationDelay: 0, chunkDelay: 0)

  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    mock.stream(prompt: prompt, context: context)
  }

  func stream(request: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    if let workout = request.workout { return mock.stream(prompt: request.prompt, context: workout) }
    return AsyncThrowingStream { continuation in
      continuation.yield(.preparing)
      continuation.yield(.chunk(request.language == .german
        ? "Beginne mit einem angenehmen Lauftempo und steigere dein Training schrittweise."
        : "Start with a comfortable running effort and build your training gradually."))
      continuation.finish()
    }
  }
}
#endif
