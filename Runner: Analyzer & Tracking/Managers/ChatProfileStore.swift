import Combine
import Foundation

/// Local setup is scoped to the StoreKit owner, independent of optional cloud sync.
@MainActor final class ChatProfileStore: ObservableObject {
  static let currentConsentVersion = RunnerChatProfile.currentConsentVersion
  @Published private(set) var profile: RunnerChatProfile?
  @Published private(set) var consentVersion: String?
  @Published private(set) var userID: String?
  var clearReceipts: ((String?) -> Void)?
  private let defaults: UserDefaults
  private let key = "runnerChat.profileRecords.v1"

  private struct Record: Codable {
    var profile: RunnerChatProfile
    var consentVersion: String?
    var consentAcceptedAt: Date?
  }

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  var isReady: Bool {
    userID != nil && profile?.isValid == true && consentVersion == Self.currentConsentVersion
  }

  func bind(uid: String?) {
    let uid = uid.flatMap { $0.isEmpty ? nil : $0 }
    guard userID != uid else { return }
    userID = uid
    guard let uid, let record = records()[uid], record.profile.isValid else {
      profile = nil
      consentVersion = nil
      return
    }
    profile = record.profile
    consentVersion = record.consentVersion
  }

  func save(profile: RunnerChatProfile) {
    guard let userID, profile.isValid else { return }
    var saved = records()
    let previous = saved[userID]
    saved[userID] = Record(
      profile: profile, consentVersion: previous?.consentVersion,
      consentAcceptedAt: previous?.consentAcceptedAt)
    persist(saved)
    self.profile = profile
    consentVersion = previous?.consentVersion
  }

  func acceptConsent() {
    guard let userID, let profile, profile.isValid else { return }
    var saved = records()
    saved[userID] = Record(
      profile: profile, consentVersion: Self.currentConsentVersion, consentAcceptedAt: Date())
    persist(saved)
    consentVersion = Self.currentConsentVersion
  }

  func withdrawConsent() {
    guard let userID else { return }
    clearReceipts?(userID)
    var saved = records()
    if var record = saved[userID] {
      record.consentVersion = nil
      record.consentAcceptedAt = nil
      saved[userID] = record
      persist(saved)
    }
    consentVersion = nil
  }

  /// Permanently removes this account's local profile and chat consent.
  func delete(uid: String) {
    var saved = records()
    saved.removeValue(forKey: uid)
    persist(saved)
    if userID == uid {
      profile = nil
      consentVersion = nil
    }
  }

  func clearLocalData() {
    clearReceipts?(nil)
    defaults.removeObject(forKey: key)
    profile = nil
    consentVersion = nil
  }

  private func records() -> [String: Record] {
    guard let data = defaults.data(forKey: key),
      let records = try? JSONDecoder().decode([String: Record].self, from: data)
    else { return [:] }
    return records.filter { $0.value.profile.isValid }
  }

  private func persist(_ records: [String: Record]) {
    guard !records.isEmpty else { defaults.removeObject(forKey: key); return }
    if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: key) }
  }
}
