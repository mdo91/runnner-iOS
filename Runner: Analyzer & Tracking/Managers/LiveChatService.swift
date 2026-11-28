import FirebaseAuth
import Foundation
import RunCore

/// Production transport. Authentication remains in Firebase; no provider credential ships in the app.
@MainActor final class LiveChatService: ChatServicing {
  let isLive = true
  private let session: URLSession

  init(session: URLSession = .shared) { self.session = session }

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
        requestLoop: for attempt in 0...1 {
          try Task.checkCancellation()
          guard Auth.auth().currentUser?.uid == input.ownerUID else {
            throw ChatServiceError.authentication
          }
          var request = try await APIClient.authenticatedChatRequest(
            path: "v1/chat/messages", method: "POST", body: body, expectedUID: input.ownerUID,
            forceRefresh: attempt > 0)
          try Task.checkCancellation()
          request.timeoutInterval = 65
          request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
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
            if attempt == 0 && ["AUTH_EXPIRED", "APP_CHECK_INVALID"].contains(code) { continue }
            if code == "SCOPE_RESTRICTED" {
              continuation.yield(.chunk("Chat.scope.refusal".localized))
              continuation.finish()
              return
            }
            await invalidateSessionIfNeeded(code: code, uid: input.ownerUID)
            throw serviceError(code: code)
          }
          guard http.value(forHTTPHeaderField: "Content-Type")?.lowercased()
            .hasPrefix("text/event-stream") == true else { throw ChatServiceError.invalidResponse }
          var parser = ChatSSEDecoder()
          var characters = 0
          var complete = false
          for try await byte in bytes {
            try Task.checkCancellation()
            guard Auth.auth().currentUser?.uid == input.ownerUID else {
              throw ChatServiceError.authentication
            }
            guard let frame = try parser.receive(byte) else { continue }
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
                ["AUTH_EXPIRED", "APP_CHECK_INVALID"].contains(failure.code) { continue requestLoop }
              if failure.code == "SCOPE_RESTRICTED", characters == 0 {
                continuation.yield(.chunk("Chat.scope.refusal".localized))
                complete = true
              } else {
                await invalidateSessionIfNeeded(code: failure.code, uid: input.ownerUID)
                throw serviceError(code: failure.code)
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

  private func invalidateSessionIfNeeded(code: String, uid: String) async {
    if ["AUTH_INVALID", "AUTH_REVOKED", "AUTH_DISABLED", "AUTH_EXPIRED"].contains(code) {
      await APIClient.confirmInvalidChatSession(uid: uid, reason: code)
    }
  }

  private func serviceError(code: String) -> ChatServiceError {
    switch code {
    case "AUTH_INVALID", "AUTH_EXPIRED", "AUTH_REVOKED", "AUTH_DISABLED": .authentication
    case "APP_CHECK_INVALID": .attestation
    case "CONSENT_REQUIRED": .consentRequired
    case "PROFILE_INVALID": .profileRequired
    case "QUOTA": .quota
    case "IN_PROGRESS": .pending
    case "DATA_CLEARED": .dataCleared
    case "PROVIDER_UNAVAILABLE": .providerFailure
    case "BUDGET", "UNAVAILABLE": .unavailable
    default: .invalidResponse
    }
  }
}

private struct ChatFailure: Decodable { let code: String; let message: String? }
private struct ChatHTTPFailure: Decodable { let error: ChatFailure }
private struct ChatDelta: Decodable { let text: String }
private struct ChatCompletion: Decodable { let requestId: UUID; let reply: String? }
