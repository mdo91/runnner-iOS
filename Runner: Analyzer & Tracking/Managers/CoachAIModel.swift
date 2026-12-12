import Foundation
import SwiftUI

@MainActor protocol CoachAIServicing {
  var configured: Bool { get }
  func currentGuestID() throws -> String?
  func prepareGuest(expectedUID: String?) async throws -> String
  func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent
  func delete(guestUID: String) async throws
}

@MainActor final class CoachAIModel: ObservableObject {
  struct Result {
    let intent: CoachAIIntent
    let revision: CoachAIPlanRevision
    let submittedAt: Date
  }

  @Published private(set) var consentGranted: Bool
  @Published private(set) var pendingDeletion: Bool
  @Published private(set) var working = false
  @Published private(set) var clearing = false
  @Published private(set) var result: Result?
  @Published private(set) var error: String?

  private enum Key {
    static let consent = "coach.ai.consentVersion"
    static let guest = "coach.ai.guestUID"
    static let pending = "coach.ai.deletionPending"
  }
  private let defaults: UserDefaults
  private let service: any CoachAIServicing
  private var task: Task<Void, Never>?

  init(service: any CoachAIServicing, defaults: UserDefaults) {
    self.defaults = defaults
    self.service = service
    consentGranted = defaults.string(forKey: Key.consent) == CoachAIRequest.consentVersion
    pendingDeletion = defaults.bool(forKey: Key.pending)
  }

  var configured: Bool { service.configured }
  var hasGuest: Bool { defaults.string(forKey: Key.guest) != nil }

  /// The caller supplies only the exact message reviewed in the disclosure sheet.
  func submit(_ input: CoachAIRequest, revision: CoachAIPlanRevision, allowNewConsent: Bool) {
    guard task == nil else { return }
    result = nil
    error = nil
    guard !pendingDeletion else { show(.pendingDeletion); return }
    guard configured else { show(.unavailable); return }
    guard consentGranted || allowNewConsent else { show(.consentRequired); return }
    if !consentGranted {
      defaults.set(CoachAIRequest.consentVersion, forKey: Key.consent)
      consentGranted = true
    }
    let submittedAt = AppRuntime.now
    working = true
    task = Task {
      defer {
        working = false
        task = nil
        if pendingDeletion { Task { await flushDeletion() } }
      }
      do {
        let uid = try await service.prepareGuest(expectedUID: defaults.string(forKey: Key.guest))
        // Save the original guest even if consent was revoked while Firebase enrolled it.
        defaults.set(uid, forKey: Key.guest)
        try Task.checkCancellation()
        guard consentGranted, !pendingDeletion else { return }
        let intent = try await service.draft(input, guestUID: uid)
        try Task.checkCancellation()
        guard consentGranted, !pendingDeletion else { return }
        result = Result(intent: intent, revision: revision, submittedAt: submittedAt)
      } catch {
        guard !Task.isCancelled, consentGranted, !pendingDeletion else { return }
        show(error as? CoachAIError ?? .unavailable)
      }
    }
  }

  func discardDraft() {
    task?.cancel()
    result = nil
    error = nil
  }

  /// Revocation takes effect locally even if the same guest cannot be reached until later.
  func revokeAndDelete() {
    defaults.removeObject(forKey: Key.consent)
    consentGranted = false
    discardDraft()
    if hasGuest || task != nil {
      defaults.set(true, forKey: Key.pending)
      pendingDeletion = true
    }
    Task { await flushDeletion() }
  }

  func flushDeletion() async {
    guard pendingDeletion, task == nil, !clearing else { return }
    clearing = true
    defer { clearing = false }
    do {
      let original = defaults.string(forKey: Key.guest)
      let current = try service.currentGuestID()
      if let owner = original ?? current {
        // Never enroll a replacement guest to delete a different guest's data.
        guard current == owner else { return }
        defaults.set(owner, forKey: Key.guest)
        try await service.delete(guestUID: owner)
      }
      defaults.removeObject(forKey: Key.guest)
      defaults.removeObject(forKey: Key.pending)
      pendingDeletion = false
    } catch {
      // Keep the original UID and the local block until the request can be retried.
    }
  }

  private func show(_ issue: CoachAIError) { error = issue.localizedDescription }
}

#if DEBUG
@MainActor final class CoachAIFixtureService: CoachAIServicing {
  let configured = true
  private var uid: String?

  func currentGuestID() throws -> String? { uid }

  func prepareGuest(expectedUID: String?) async throws -> String {
    let value = expectedUID ?? "coach-fixture-guest"
    uid = value
    return value
  }

  func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent {
    guard uid == guestUID else { throw CoachAIError.unavailable }
    let json = Data(#"""
      {"intent":{"type":"create_plan","goal":"10k","raceDate":null,"availableWeekdays":[2,4,7],"longRunWeekday":7,"minutesPerRun":50}}
      """#.utf8)
    return try JSONDecoder().decode(CoachAIReply.self, from: json).intent
  }

  func delete(guestUID: String) async throws {
    guard uid == guestUID else { throw CoachAIError.pendingDeletion }
    uid = nil
  }
}
#endif
