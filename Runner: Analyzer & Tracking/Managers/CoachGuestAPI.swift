import CryptoKit
import FirebaseAppCheck
import FirebaseAuth
import FirebaseCore
import Foundation
import Security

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

  func rememberedGuestID() throws -> String? {
    guard let record = try CoachGuestDeletionStore.load(), record.token != nil else { return nil }
    return record.uid
  }

  func currentGuestID() throws -> String? {
    guard identityConfiguration != nil else { return nil }
    let (auth, _) = try services()
    guard let user = auth.currentUser else { return nil }
    guard user.isAnonymous else { throw CoachAIError.unavailable }
    return user.uid
  }

  func prepareGuest(expectedUID: String?) async throws -> String {
    let (auth, _) = try services()
    if let existing = auth.currentUser {
      guard existing.isAnonymous, expectedUID == nil || existing.uid == expectedUID else {
        throw CoachAIError.guestSessionEnded
      }
      return existing.uid
    }
    guard expectedUID == nil else { throw CoachAIError.guestSessionEnded }
    let user = try await auth.signInAnonymously().user
    guard user.isAnonymous, auth.currentUser?.uid == user.uid else { throw CoachAIError.unavailable }
    return user.uid
  }

  func ensureDeletionCredential(guestUID: String) async throws {
    let scope = try deletionScope()
    if let saved = try CoachGuestDeletionStore.load(), saved.token != nil || saved.isForGuest(guestUID) {
      guard saved.isForGuest(guestUID), saved.scope == scope, saved.token != nil else {
        throw CoachAIError.guestSessionEnded
      }
      return
    }
    let data = try await send(item: "session", method: "POST", status: 200, authorization: .firebase(guestUID))
    guard data.count <= 8_192, let reply = try? JSONDecoder().decode(SessionReply.self, from: data),
      !reply.deletionToken.isEmpty, reply.deletionToken.utf8.count <= 4_096,
      reply.deletionToken.utf8.allSatisfy({ (33...126).contains($0) })
    else { throw CoachAIError.unavailable }
    try CoachGuestDeletionStore.save(.init(uid: guestUID, scope: scope, token: reply.deletionToken))
  }

  func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent {
    let body = try await send(
      item: "drafts", method: "POST", status: 200, body: JSONEncoder().encode(input), authorization: .firebase(guestUID))
    guard try currentGuestID() == guestUID else { throw CoachAIError.guestSessionEnded }
    guard body.count <= 8_192, let reply = try? JSONDecoder().decode(CoachAIReply.self, from: body) else {
      throw CoachAIError.invalidDraft
    }
    return reply.intent
  }

  func delete(guestUID: String) async throws {
    let scope = try deletionScope()
    let saved = try CoachGuestDeletionStore.load()
    let originalRecord = saved?.isForGuest(guestUID) == true
    if let saved, saved.token != nil || originalRecord {
      guard originalRecord, saved.scope == scope else { throw CoachAIError.guestSessionEnded }
    }
    // A cleared token records a 204. Keep that acknowledgement through local sign-out and preference cleanup.
    if !(originalRecord && saved?.token == nil) {
      let authorization = saved?.token.map(Authorization.deletion) ?? .firebase(guestUID)
      do {
        _ = try await send(item: "data", method: "DELETE", status: 204, authorization: authorization)
      } catch CoachAIError.guestSessionEnded where saved?.token != nil && (try? currentGuestID()) == guestUID {
        _ = try await send(item: "data", method: "DELETE", status: 204, authorization: .firebase(guestUID))
      }
      try CoachGuestDeletionStore.save(.init(uid: guestUID, scope: scope, token: nil))
    }
    let (auth, _) = try services()
    if auth.currentUser?.uid == guestUID { try auth.signOut() }
  }

  private func deletionScope() throws -> CoachGuestDeletionRecord.Scope {
    guard let baseURL, let identity = identityConfiguration, let project = identity.projectID else {
      throw CoachAIError.unavailable
    }
    return .init(baseURL: baseURL, project: project, app: identity.googleAppID)
  }

  private var configuration: [String: Any]? {
    guard let url = bundle.url(forResource: "ServiceConfig", withExtension: "plist"),
      let data = try? Data(contentsOf: url)
    else { return nil }
    return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
  }

  private var baseURL: URL? {
    guard let raw = configuration?["COACH_API_BASE_URL"] as? String,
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

  private enum Authorization {
    case firebase(String), deletion(String)
  }

  private func send(
    item: String, method: String, status: Int, body: Data? = nil, authorization: Authorization
  ) async throws -> Data {
    do {
      return try await sendOnce(
        item: item, method: method, status: status, body: body, authorization: authorization, refresh: false)
    } catch let failure as CoachAIError where failure == .sessionExpired || failure == .verificationFailed {
      // A rejected credential never reached provider admission. Refresh once for the same request and owner.
      return try await sendOnce(
        item: item, method: method, status: status, body: body, authorization: authorization, refresh: true)
    }
  }

  private func sendOnce(
    item: String, method: String, status: Int, body: Data?, authorization: Authorization, refresh: Bool
  ) async throws -> Data {
    guard let baseURL else { throw CoachAIError.unavailable }
    let (auth, check) = try services()
    let header: String
    switch authorization {
    case .firebase(let uid):
      guard let user = auth.currentUser, user.isAnonymous, user.uid == uid else {
        throw CoachAIError.guestSessionEnded
      }
      header = try await firebaseAuthorization(user, refresh: refresh)
    case .deletion(let token):
      header = "CoachDeletion \(token)"
    }
    let attestation: AppCheckToken
    do { attestation = try await check.token(forcingRefresh: refresh) }
    catch { throw CoachAIError.verificationFailed }
    if case .firebase(let uid) = authorization, auth.currentUser?.uid != uid {
      throw CoachAIError.guestSessionEnded
    }
    let url = baseURL.appendingPathComponent("v1").appendingPathComponent("coach").appendingPathComponent(item)
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    request.httpMethod = method
    request.httpBody = body
    request.setValue(header, forHTTPHeaderField: "Authorization")
    request.setValue(attestation.token, forHTTPHeaderField: "X-Firebase-AppCheck")
    if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    try Task.checkCancellation()
    let (data, response) = try await session.data(for: request)
    guard let response = response as? HTTPURLResponse else { throw CoachAIError.unavailable }
    guard response.statusCode == status else { throw Self.failure(data, status: response.statusCode) }
    return data
  }

  private func firebaseAuthorization(_ user: User, refresh: Bool) async throws -> String {
    do {
      let token = try await user.getIDToken(forcingRefresh: refresh)
      return "Bearer \(token)"
    } catch {
      let code = AuthErrorCode(rawValue: (error as NSError).code)
      switch code {
      case .userTokenExpired: throw refresh ? CoachAIError.guestSessionEnded : .sessionExpired
      case .userDisabled, .userNotFound, .invalidUserToken: throw CoachAIError.guestSessionEnded
      default: throw CoachAIError.unavailable
      }
    }
  }

  private struct SessionReply: Decodable {
    let deletionToken: String
  }

  private struct APIFailure: Decodable {
    struct Detail: Decodable { let code: String }
    let error: Detail
  }

  static func failure(_ data: Data, status: Int) -> CoachAIError {
    let code = (try? JSONDecoder().decode(APIFailure.self, from: data))?.error.code
    switch code {
    case "COACH_COMPLETED": return .alreadyCompleted
    case "IN_PROGRESS": return .inProgress
    case "COACH_REQUEST_ENDED", "REQUEST_CONFLICT", "INVALID_REQUEST": return .requestEnded
    case "AUTH_EXPIRED": return .sessionExpired
    case "APP_CHECK_INVALID": return .verificationFailed
    case "AUTH_INVALID", "AUTH_REVOKED", "AUTH_DISABLED", "DATA_CLEARED": return .guestSessionEnded
    case "CONSENT_REQUIRED": return .consentRequired
    default: return status == 429 ? .quota : .unavailable
    }
  }
}

private struct CoachGuestDeletionRecord: Codable {
  struct Scope: Codable, Equatable {
    let baseURL: URL
    let project: String
    let app: String
  }

  let uid: String?
  let fingerprint: Data
  let scope: Scope
  let token: String?

  init(uid: String, scope: Scope, token: String?) {
    // An acknowledged deletion needs only a fingerprint to finish local cleanup after a restart.
    self.uid = token == nil ? nil : uid
    fingerprint = Self.fingerprint(of: uid)
    self.scope = scope
    self.token = token
  }

  func isForGuest(_ uid: String) -> Bool { fingerprint == Self.fingerprint(of: uid) }

  private static func fingerprint(of uid: String) -> Data { Data(SHA256.hash(data: Data(uid.utf8))) }
}

private enum CoachGuestDeletionStore {
  private static var query: [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: "com.run.mdo.analyze.track.coach-guest",
     kSecAttrAccount as String: "deletion-credential"]
  }

  static func load() throws -> CoachGuestDeletionRecord? {
    var lookup = query
    lookup[kSecReturnData as String] = true
    lookup[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    let status = SecItemCopyMatching(lookup as CFDictionary, &value)
    if status == errSecItemNotFound { return nil }
    guard status == errSecSuccess, let data = value as? Data else { throw CoachAIError.unavailable }
    return try JSONDecoder().decode(CoachGuestDeletionRecord.self, from: data)
  }

  static func save(_ record: CoachGuestDeletionRecord) throws {
    let data = try JSONEncoder().encode(record)
    var item = query
    item[kSecValueData as String] = data
    item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    let status = SecItemAdd(item as CFDictionary, nil)
    if status == errSecDuplicateItem {
      let attributes = [kSecValueData as String: data] as CFDictionary
      guard SecItemUpdate(query as CFDictionary, attributes) == errSecSuccess else { throw CoachAIError.unavailable }
    } else if status != errSecSuccess {
      throw CoachAIError.unavailable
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
