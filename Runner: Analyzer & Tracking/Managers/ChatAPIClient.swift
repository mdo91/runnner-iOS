import FirebaseAppCheck
import FirebaseAuth
import Foundation

@MainActor extension APIClient {
  private static let chatDeletionQueue = ChatDataDeletionQueue(defaults: AppRuntime.defaults)
  private static func chatBaseURL(for environment: ChatServiceEnvironment) -> URL? {
    guard let url = Bundle.main.url(forResource: "ServiceConfig", withExtension: "plist"),
      let data = try? Data(contentsOf: url),
      let config = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return nil }
    return environment.baseURL(in: config)
  }

  private static let proDeletion = ProChatDeletionStore(defaults: AppRuntime.defaults)
  static let chatSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    return URLSession(configuration: config, delegate: ChatNoRedirect(), delegateQueue: nil)
  }()

  private static func proRequest(
    path: String, environment: ChatServiceEnvironment, refresh: Bool
  ) async throws -> URLRequest {
    guard !AppRuntime.isFixture, AccountManager.configured, let baseURL = chatBaseURL(for: environment)
    else { throw APIError.notReady }
    let check: AppCheckToken
    do { check = try await AppCheck.appCheck().token(forcingRefresh: refresh) }
    catch { throw ChatServiceError.attestation }
    try Task.checkCancellation()
    var request = URLRequest(url: baseURL.appendingPathComponent(path))
    request.setValue(check.token, forHTTPHeaderField: "X-Firebase-AppCheck")
    request.cachePolicy = .reloadIgnoringLocalCacheData
    request.timeoutInterval = 65
    return request
  }

  static func proChatRequest(
    owner: String, proof: String, environment: ChatServiceEnvironment, body: Data, forceRefresh: Bool
  ) async throws -> URLRequest {
    guard !proof.isEmpty else { throw ChatServiceError.proRequired }
    var request = try await proRequest(path: "v1/chat/messages", environment: environment, refresh: forceRefresh)
    let deletionKey = try proDeletion.credential(for: owner, environment: environment)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue(proof, forHTTPHeaderField: "X-Runner-Transaction")
    request.setValue(deletionKey, forHTTPHeaderField: "X-Runner-Deletion-Key")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
    return request
  }

  static func scheduleProChatDeletion(owner: String) {
    guard !AppRuntime.isFixture else { return }
    proDeletion.enqueue(owner: owner)
    Task { await flushProChatDeletion() }
  }

  static func scheduleAllProChatDeletions() {
    guard !AppRuntime.isFixture else { return }
    proDeletion.enqueueAll()
    Task { await flushProChatDeletion() }
  }

  static func flushProChatDeletion() async {
    guard !AppRuntime.isFixture, AccountManager.configured else { return }
    await proDeletion.flush { credential in
      for attempt in 0...1 {
        var request = try await proRequest(
          path: "v1/chat/data", environment: credential.environment, refresh: attempt > 0)
        request.httpMethod = "DELETE"
        request.setValue(credential.key, forHTTPHeaderField: "X-Runner-Deletion-Key")
        let (data, response) = try await chatSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw APIError.unavailable }
        if (200...299).contains(http.statusCode) { return }
        if attempt == 0, (try? JSONDecoder().decode(ChatDeletionError.self, from: data))?.error.code == "APP_CHECK_INVALID" {
          continue
        }
        throw APIError.unavailable
      }
    }
  }

  // Firebase credentials remain valid only for clearing legacy account-owned receipts.
  private static func legacyDeletionRequest(
    expectedUID: String, forceRefresh: Bool = false
  ) async throws -> URLRequest {
    guard !AppRuntime.isFixture, AccountManager.configured, let baseURL = chatBaseURL(for: .production),
      let user = Auth.auth().currentUser, user.uid == expectedUID else { throw APIError.notReady }
    let identity: String
    do {
      identity = try await user.getIDToken(forcingRefresh: forceRefresh)
    } catch {
      let code = AuthErrorCode(rawValue: (error as NSError).code)
      if let code, [AuthErrorCode.invalidUserToken, .userTokenExpired, .userDisabled, .userNotFound].contains(code) {
        await confirmInvalidChatSession(uid: expectedUID, reason: "AUTH_INVALID")
        throw APIError.authentication
      }
      throw APIError.unavailable
    }
    let attestation: AppCheckToken
    do { attestation = try await AppCheck.appCheck().token(forcingRefresh: forceRefresh) }
    catch { throw APIError.unavailable }
    guard Auth.auth().currentUser?.uid == expectedUID else { throw APIError.authentication }
    var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/data"))
    request.httpMethod = "DELETE"
    request.timeoutInterval = 65
    request.setValue("Bearer \(identity)", forHTTPHeaderField: "Authorization")
    request.setValue(attestation.token, forHTTPHeaderField: "X-Firebase-AppCheck")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.cachePolicy = .reloadIgnoringLocalCacheData
    return request
  }

  static func confirmInvalidChatSession(uid: String, reason: String) async {
    await MainActor.run {
      NotificationCenter.default.post(
        name: .runnerAuthenticationInvalidated, object: nil, userInfo: ["uid": uid, "reason": reason])
    }
  }

  static func scheduleChatDataDeletion(uid: String) {
    guard !AppRuntime.isFixture, AccountManager.configured else { return }
    chatDeletionQueue.enqueue(uid: uid)
    Task { await flushChatDataDeletion(expectedUID: uid) }
  }

  static func flushChatDataDeletion(expectedUID: String) async {
    guard !AppRuntime.isFixture, AccountManager.configured else { return }
    do { try await completePendingChatDataDeletion(expectedUID: expectedUID) }
    catch { /* Keep the withdrawal pending until the same account reconnects. */ }
  }

  private static func completePendingChatDataDeletion(expectedUID: String) async throws {
    try await chatDeletionQueue.flush(uid: expectedUID) { uid in
      guard Auth.auth().currentUser?.uid == uid else { throw APIError.authentication }
      try await sendChatDataDeletion(expectedUID: uid)
    }
  }

  static func deleteChatData(expectedUID: String) async throws {
    guard !AppRuntime.isFixture else { return }
    chatDeletionQueue.enqueue(uid: expectedUID)
    try await completePendingChatDataDeletion(expectedUID: expectedUID)
  }

  private static func sendChatDataDeletion(expectedUID: String) async throws {
    for attempt in 0...1 {
      let request = try await legacyDeletionRequest(expectedUID: expectedUID, forceRefresh: attempt > 0)
      let (data, response) = try await chatSession.data(for: request)
      guard Auth.auth().currentUser?.uid == expectedUID,
        let response = response as? HTTPURLResponse else { throw APIError.authentication }
      if (200...299).contains(response.statusCode) { return }
      let failure = try? JSONDecoder().decode(ChatDeletionError.self, from: data)
      let code = failure?.error.code ?? "PROVIDER_UNAVAILABLE"
      if attempt == 0, ["AUTH_EXPIRED", "APP_CHECK_INVALID"].contains(code) { continue }
      if ["AUTH_INVALID", "AUTH_EXPIRED", "AUTH_REVOKED", "AUTH_DISABLED"].contains(code) {
        await confirmInvalidChatSession(uid: expectedUID, reason: code)
        throw APIError.authentication
      }
      throw APIError.unavailable
    }
    throw APIError.unavailable
  }
}
private struct ChatDeletionError: Decodable {
  struct Failure: Decodable { let code: String }
  let error: Failure
}

// Purchase proof and the deletion key must never follow a server redirect.
private final class ChatNoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

#if RUNNER_SANDBOX_CHECK
  @MainActor extension APIClient {
    // Opt-in physical-device smoke test. Send no profile, workout, consent or
    // message. The service checks App Check and Pro before parsing the body.
    static func checkSandboxAccess(_ store: ProStore) async {
      do {
        var request = try await proRequest(path: "v1/chat/messages", environment: .sandbox, refresh: false)
        try Task.checkCancellation()
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("{}".utf8)
        let signed = store.isSandboxPurchase == true
        if signed, let proof = store.proofJWS {
          request.setValue(proof, forHTTPHeaderField: "X-Runner-Transaction")
          request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Runner-Deletion-Key")
        }
        let (data, response) = try await chatSession.data(for: request)
        let code = try JSONDecoder().decode(ChatDeletionError.self, from: data).error.code
        let expected = signed ? "CONSENT_REQUIRED" : "PRO_REQUIRED"
        let allowed = ["APP_CHECK_INVALID", "PRO_REQUIRED", "VERIFICATION_UNAVAILABLE", "CONSENT_REQUIRED"]
        let outcome = allowed.contains(code) ? code : "OTHER"
        let passed = (response as? HTTPURLResponse)?.statusCode == 403 && code == expected
        print("RUNNER_CHECK backend signed=\(signed) outcome=\(outcome) pass=\(passed)")
      } catch ChatServiceError.attestation {
        print("RUNNER_CHECK backend failed=attestation")
      } catch {
        if !Task.isCancelled { print("RUNNER_CHECK backend failed=request") }
      }
    }
  }
#endif
