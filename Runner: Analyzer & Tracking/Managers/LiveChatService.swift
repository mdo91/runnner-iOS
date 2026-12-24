import Foundation
import RunCore

extension ProStore: ChatPurchaseAccess {}

/// StoreKit proves the purchase to the server. No credentials enter the AI request body.
@MainActor final class LiveChatService: ProChatServicing {
  let isLive = true
  private let session: URLSession

  weak var store: (any ChatPurchaseAccess)?

  init(session: URLSession? = nil) { self.session = session ?? APIClient.chatSession }

  func clearReceipts(owner: String?) {
    if let owner { APIClient.scheduleProChatDeletion(owner: owner) }
    else { APIClient.scheduleAllProChatDeletions() }
  }

  func stream(prompt: String, context: ChatRunContext) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    AsyncThrowingStream { $0.finish(throwing: ChatServiceError.authentication) }
  }

  func stream(request input: ChatRequest) -> AsyncThrowingStream<ChatStreamEvent, Error> {
    let (stream, continuation) = AsyncThrowingStream<ChatStreamEvent, Error>.makeStream()
    let task = Task { @MainActor in
      do {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(input)
        guard body.count <= ChatRequest.maximumEncodedBytes else { throw ChatServiceError.invalidResponse }
        continuation.yield(.preparing)
        Task { await APIClient.flushProChatDeletion() }
        requestLoop: for attempt in 0...1 {
          try Task.checkCancellation()
          guard let store, let authorization = store.chatAuthorization(for: input.ownerUID) else {
            throw ChatServiceError.proRequired
          }
          let proof = authorization.proof
          let request = try await APIClient.proChatRequest(
            owner: input.ownerUID, proof: proof, environment: authorization.environment,
            body: body, forceRefresh: attempt > 0)
          try Task.checkCancellation()
          guard let current = store.chatAuthorization(for: input.ownerUID),
            current.environment == authorization.environment, current.proof == proof
          else { throw ChatServiceError.verificationUnavailable }
          let (bytes, response) = try await session.bytes(for: request)
          guard let http = response as? HTTPURLResponse else { throw ChatServiceError.invalidResponse }
          if !(200...299).contains(http.statusCode) {
            var data = Data()
            for try await byte in bytes {
              guard data.count < 65_536 else { throw ChatServiceError.invalidResponse }
              data.append(byte)
            }
            let failure = try? JSONDecoder().decode(ChatHTTPFailure.self, from: data).error
            let code = failure?.code ?? "UNAVAILABLE"
            if attempt == 0 && code == "APP_CHECK_INVALID" { continue }
            if code == "SCOPE_RESTRICTED" {
              continuation.yield(.chunk("Chat.scope.refusal".localized))
              continuation.finish()
              return
            }
            if code == "PRO_REQUIRED" { await store.rejectProof(proof) }
            throw Self.serviceError(code: code, resetAt: failure?.resetAt)
          }
          guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .hasPrefix("text/event-stream") == true else { throw ChatServiceError.invalidResponse }
          var parser = ChatSSEDecoder()
          var characters = 0
          var complete = false
          for try await byte in bytes {
            try Task.checkCancellation()
            guard let frame = try parser.receive(byte) else { continue }
            guard store.chatAuthorization(for: input.ownerUID)?.environment == authorization.environment
            else { throw ChatServiceError.proRequired }
            switch frame.event {
            case "delta":
              let delta = try JSONDecoder().decode(ChatDelta.self, from: frame.data)
              characters += delta.text.count
              guard characters <= 20_000 else { throw ChatServiceError.responseTooLong }
              if !delta.text.isEmpty { continuation.yield(.chunk(delta.text)) }
            case "completed":
              let result = try JSONDecoder().decode(ChatCompletion.self, from: frame.data)
              guard result.requestId == input.requestId else { throw ChatServiceError.invalidResponse }
              if characters == 0, let reply = result.reply, !reply.isEmpty {
                guard reply.count <= 20_000 else { throw ChatServiceError.responseTooLong }
                characters = reply.count
                continuation.yield(.chunk(reply))
              }
              guard characters > 0 else { throw ChatServiceError.emptyResponse }
              complete = true
            case "error":
              let failure = try JSONDecoder().decode(ChatFailure.self, from: frame.data)
              if characters == 0, attempt == 0,
                failure.code == "APP_CHECK_INVALID" { continue requestLoop }
              if failure.code == "SCOPE_RESTRICTED", characters == 0 {
                continuation.yield(.chunk("Chat.scope.refusal".localized))
                complete = true
              } else {
                if failure.code == "PRO_REQUIRED" { await store.rejectProof(proof) }
                throw Self.serviceError(code: failure.code, resetAt: failure.resetAt)
              }
            case "ping", "preparing": break
            default: throw ChatServiceError.invalidResponse
            }
            if complete { break }
          }
          guard complete else { throw ChatServiceError.invalidResponse }
          continuation.finish()
          return
        }
        throw ChatServiceError.authentication
      } catch is CancellationError {
        continuation.finish(throwing: CancellationError())
      } catch let error as ChatServiceError {
        continuation.finish(throwing: error)
      } catch let error as URLError {
        continuation.finish(throwing: error)
      } catch let error as APIClient.APIError {
        switch error {
        case .authentication: continuation.finish(throwing: ChatServiceError.authentication)
        default: continuation.finish(throwing: ChatServiceError.unavailable)
        }
      } catch {
        continuation.finish(throwing: ChatServiceError.invalidResponse)
      }
    }
    continuation.onTermination = { @Sendable _ in task.cancel() }
    return stream
  }

  static func serviceError(code: String, resetAt: String? = nil) -> ChatServiceError {
    switch code {
    case "PRO_REQUIRED": return .proRequired
    case "VERIFICATION_UNAVAILABLE": return .verificationUnavailable
    case "APP_CHECK_INVALID": return .attestation
    case "CONSENT_REQUIRED": return .consentRequired
    case "PROFILE_INVALID": return .profileRequired
    case "DAILY_LIMIT":
      guard let resetAt else { return .quota }
      let formatter = ISO8601DateFormatter()
      formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
      guard let date = formatter.date(from: resetAt) ?? ISO8601DateFormatter().date(from: resetAt)
      else { return .quota }
      return .dailyLimit(date)
    case "RATE_LIMIT": return .rateLimit
    case "QUOTA": return .quota
    case "IN_PROGRESS": return .pending
    case "DATA_CLEARED": return .dataCleared
    case "PROVIDER_UNAVAILABLE": return .providerFailure
    case "BUDGET": return .budget
    case "UNAVAILABLE": return .unavailable
    default: return .invalidResponse
    }
  }
}

private struct ChatFailure: Decodable { let code: String; let resetAt: String? }
private struct ChatHTTPFailure: Decodable { let error: ChatFailure }
private struct ChatDelta: Decodable { let text: String }
private struct ChatCompletion: Decodable { let requestId: UUID; let reply: String? }
