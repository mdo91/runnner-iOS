import FirebaseAppCheck
import FirebaseAuth
import Foundation

struct APIClient {
  static var baseURL: URL? {
    guard let path = Bundle.main.path(forResource: "ServiceConfig", ofType: "plist"),
      let values = NSDictionary(contentsOfFile: path), let raw = values["API_BASE_URL"] as? String,
      let url = URL(string: raw), url.scheme == "https"
    else { return nil }
    return url
  }
  static func request(path: String, method: String, body: Data? = nil, expectedUID: String? = nil) async throws -> Data {
    guard !AppRuntime.isFixture else { throw APIError.notReady }
    guard let baseURL, let user = Auth.auth().currentUser else { throw APIError.notReady }
    let uid = user.uid
    guard expectedUID == nil || expectedUID == uid else { throw APIError.authentication }
    let identity = try await user.getIDToken()
    let attestation = try await AppCheck.appCheck().token(forcingRefresh: false)
    guard Auth.auth().currentUser?.uid == uid else { throw APIError.authentication }
    var request = URLRequest(url: baseURL.appendingPathComponent(path))
    request.httpMethod = method
    request.httpBody = body
    request.timeoutInterval = 35
    request.setValue("Bearer \(identity)", forHTTPHeaderField: "Authorization")
    request.setValue(attestation.token, forHTTPHeaderField: "X-Firebase-AppCheck")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let (data, response) = try await URLSession.shared.data(for: request)
    guard Auth.auth().currentUser?.uid == uid else { throw APIError.authentication }
    guard let http = response as? HTTPURLResponse else { throw APIError.unavailable }
    guard (200...299).contains(http.statusCode) else {
      if http.statusCode == 401 { throw APIError.authentication }
      throw APIError.unavailable
    }
    return data
  }
  static func deleteAccount(expectedUID: String) async throws {
    _ = try await request(path: "v1/account", method: "DELETE", expectedUID: expectedUID)
  }
  static func encode<T: Encodable>(_ input: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = .sortedKeys
    return try encoder.encode(input)
  }
  enum APIError: Error {
    case notReady, authentication, unavailable
  }
}
