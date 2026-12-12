import FirebaseAppCheck
import FirebaseAuth
import FirebaseCore
import Foundation

@MainActor extension CoachAIModel {
  static func local() -> CoachAIModel {
    #if DEBUG
    if AppRuntime.scenario?.hasPrefix("coach-ai") == true {
      return CoachAIModel(service: CoachAIFixtureService(), defaults: AppRuntime.defaults)
    }
    #endif
    return CoachAIModel(service: CoachGuestAPI(), defaults: AppRuntime.defaults)
  }
}

@MainActor final class CoachGuestAPI: CoachAIServicing {
  private static let firebaseAppName = "RunnerCoachGuest"
  private let bundle: Bundle
  private let session: URLSession

  init(bundle: Bundle = .main) {
    self.bundle = bundle
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    session = URLSession(configuration: configuration, delegate: CoachNoRedirect(), delegateQueue: nil)
  }

  var configured: Bool { configuration?["COACH_AI_ENABLED"] as? Bool == true && identityConfiguration != nil && baseURL != nil }

  func currentGuestID() throws -> String? {
    let (auth, _) = try services()
    guard let user = auth.currentUser else { return nil }
    guard user.isAnonymous else { throw CoachAIError.unavailable }
    return user.uid
  }

  func prepareGuest(expectedUID: String?) async throws -> String {
    let (auth, _) = try services()
    if let existing = auth.currentUser {
      guard existing.isAnonymous, expectedUID == nil || existing.uid == expectedUID else {
        throw CoachAIError.pendingDeletion
      }
      return existing.uid
    }
    guard expectedUID == nil else { throw CoachAIError.pendingDeletion }
    let user = try await auth.signInAnonymously().user
    guard user.isAnonymous, auth.currentUser?.uid == user.uid else { throw CoachAIError.unavailable }
    return user.uid
  }

  func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent {
    let request = try await makeRequest(
      item: "drafts", method: "POST", body: JSONEncoder().encode(input), uid: guestUID)
    try Task.checkCancellation()
    let (body, response) = try await session.data(for: request)
    guard try currentGuestID() == guestUID, let response = response as? HTTPURLResponse else {
      throw CoachAIError.unavailable
    }
    guard response.statusCode == 200 else { throw failure(body, status: response.statusCode) }
    guard body.count <= 8_192, let reply = try? JSONDecoder().decode(CoachAIReply.self, from: body) else {
      throw CoachAIError.invalidDraft
    }
    return reply.intent
  }

  func delete(guestUID: String) async throws {
    let request = try await makeRequest(item: "data", method: "DELETE", body: nil, uid: guestUID)
    let (body, response) = try await session.data(for: request)
    guard let response = response as? HTTPURLResponse else { throw CoachAIError.unavailable }
    guard response.statusCode == 204 else { throw failure(body, status: response.statusCode) }
    let (auth, _) = try services()
    if auth.currentUser?.uid == guestUID { try auth.signOut() }
  }

  private var configuration: [String: Any]? {
    guard let url = bundle.url(forResource: "ServiceConfig", withExtension: "plist"),
      let data = try? Data(contentsOf: url)
    else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  private var baseURL: URL? {
    guard let config = configuration,
      let raw = (config["COACH_API_BASE_URL"] ?? config["CHAT_API_BASE_URL"]) as? String,
      let url = URL(string: raw), url.scheme == "https", let host = url.host, !host.isEmpty,
      url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
    else { return nil }
    return url
  }

  private var identityConfiguration: FirebaseOptions? {
    guard let path = bundle.path(forResource: "CoachFirebase-Info", ofType: "plist"),
      let options = FirebaseOptions(contentsOfFile: path),
      let project = options.projectID, !project.isEmpty,
      options.projectID != FirebaseApp.app()?.options.projectID,
      options.googleAppID != FirebaseApp.app()?.options.googleAppID
    else { return nil }
    return options
  }

  private func services() throws -> (Auth, AppCheck) {
    guard let options = identityConfiguration else { throw CoachAIError.unavailable }
    if FirebaseApp.app(name: Self.firebaseAppName) == nil {
      if FirebaseApp.app() == nil { AppCheck.setAppCheckProviderFactory(AttestationFactory()) }
      FirebaseApp.configure(name: Self.firebaseAppName, options: options)
    }
    guard let app = FirebaseApp.app(name: Self.firebaseAppName),
      let check = AppCheck.appCheck(app: app) else { throw CoachAIError.unavailable }
    check.isTokenAutoRefreshEnabled = false
    return (Auth.auth(app: app), check)
  }

  private func makeRequest(item: String, method: String, body: Data?, uid: String) async throws -> URLRequest {
    guard let baseURL else { throw CoachAIError.unavailable }
    let (auth, check) = try services()
    guard let user = auth.currentUser, user.isAnonymous, user.uid == uid else {
      throw CoachAIError.pendingDeletion
    }
    let token = try await user.getIDToken(forcingRefresh: false)
    let attestation = try await check.token(forcingRefresh: false)
    guard auth.currentUser?.uid == uid else { throw CoachAIError.pendingDeletion }
    let url = baseURL.appendingPathComponent("v1").appendingPathComponent("coach").appendingPathComponent(item)
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    request.httpMethod = method
    request.httpBody = body
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue(attestation.token, forHTTPHeaderField: "X-Firebase-AppCheck")
    if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    return request
  }

  private struct APIFailure: Decodable {
    struct Detail: Decodable { let code: String }
    let error: Detail
  }

  private func failure(_ data: Data, status: Int) -> CoachAIError {
    let code = (try? JSONDecoder().decode(APIFailure.self, from: data))?.error.code
    switch code {
    case "COACH_COMPLETED", "IN_PROGRESS": return .alreadyCompleted
    case "CONSENT_REQUIRED": return .consentRequired
    default: return status == 429 ? .quota : .unavailable
    }
  }
}

private final class CoachNoRedirect: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}
