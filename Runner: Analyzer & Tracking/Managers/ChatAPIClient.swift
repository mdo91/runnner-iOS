import FirebaseAppCheck
import FirebaseAuth
import Foundation

@MainActor extension APIClient {
  private static let chatDeletionQueue = ChatDataDeletionQueue(defaults: AppRuntime.defaults)
  static var chatBaseURL: URL? {
    guard let path = Bundle.main.path(forResource: "ServiceConfig", ofType: "plist"),
      let values = NSDictionary(contentsOfFile: path),
      let raw = values["CHAT_API_BASE_URL"] as? String,
      let url = URL(string: raw), url.scheme == "https", url.host != nil,
      url.user == nil, url.password == nil else { return nil }
    return url
  }

  static func authenticatedChatRequest(
    path: String, method: String, body: Data?, expectedUID: String, forceRefresh: Bool = false
  ) async throws -> URLRequest {
    guard !AppRuntime.isFixture, AccountManager.configured, let baseURL = chatBaseURL,
      let user = Auth.auth().currentUser, user.uid == expectedUID else { throw APIError.notReady }
    if method == "POST", path == "v1/chat/messages" {
      try await completePendingChatDataDeletion(expectedUID: expectedUID)
      guard Auth.auth().currentUser?.uid == expectedUID else { throw APIError.authentication }
    }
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
    var request = URLRequest(url: baseURL.appendingPathComponent(path))
    request.httpMethod = method
    request.httpBody = body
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
    guard chatBaseURL != nil else { throw APIError.notReady }
    for attempt in 0...1 {
      let request = try await authenticatedChatRequest(
        path: "v1/chat/data", method: "DELETE", body: nil, expectedUID: expectedUID,
        forceRefresh: attempt > 0)
      let (data, response) = try await URLSession.shared.data(for: request)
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
