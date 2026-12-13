import Foundation
import SwiftUI

@MainActor protocol CoachAIServicing {
  var configured: Bool { get }
  func rememberedGuestID() throws -> String?
  func currentGuestID() throws -> String?
  func prepareGuest(expectedUID: String?) async throws -> String
  func ensureDeletionCredential(guestUID: String) async throws
  func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent
  func delete(guestUID: String) async throws
}

@MainActor final class CoachAIModel: ObservableObject {
  struct Result {
    let intent: CoachAIIntent
    let revision: CoachAIPlanRevision
    let submittedAt: Date
  }

  enum RetryAction: Equatable { case sameRequest, newRequest }

  private struct Attempt {
    let input: CoachAIRequest
    let revision: CoachAIPlanRevision
    let submittedAt = AppRuntime.now
    // A receipt is retained for 24 hours. Use a monotonic deadline for same-request retries.
    let resendBefore = ContinuousClock.now + .seconds(23 * 60 * 60)
  }

  @Published private(set) var consentGranted: Bool
  @Published private(set) var pendingDeletion: Bool
  @Published private(set) var working = false
  @Published private(set) var clearing = false
  @Published private(set) var result: Result?
  @Published private(set) var error: String?
  @Published private(set) var retryAction: RetryAction?

  private enum Key {
    static let consent = "coach.ai.consentVersion"
    static let guest = "coach.ai.guestUID"
    static let pending = "coach.ai.deletionPending"
  }
  private let defaults: UserDefaults
  private let service: any CoachAIServicing
  private var task: Task<Void, Never>?
  private var attempt: Attempt?

  init(service: any CoachAIServicing, defaults: UserDefaults) {
    self.defaults = defaults
    self.service = service
    let pending = defaults.bool(forKey: Key.pending)
    pendingDeletion = pending
    consentGranted = !pending && defaults.string(forKey: Key.consent) == CoachAIRequest.consentVersion
  }

  var configured: Bool { service.configured }
  var hasGuest: Bool {
    if (try? rememberedGuestID()) != nil { return true }
    return configured && (try? service.currentGuestID()) != nil
  }
  var retryableRequest: CoachAIRequest? { retryAction == .sameRequest ? attempt?.input : nil }

  /// The caller supplies only the exact message reviewed in the disclosure sheet.
  func submit(
    _ input: CoachAIRequest, revision: CoachAIPlanRevision, allowNewConsent: Bool, confirmedNewRequest: Bool = false
  ) {
    guard task == nil else { return }
    guard !pendingDeletion else { show(.pendingDeletion); return }
    guard configured else { show(.unavailable); return }
    guard consentGranted || allowNewConsent else { show(.consentRequired); return }
    guard retryAction == nil || confirmedNewRequest else { return }
    if !consentGranted {
      defaults.set(CoachAIRequest.consentVersion, forKey: Key.consent)
      consentGranted = true
    }
    start(Attempt(input: input, revision: revision))
  }

  func retry() {
    guard task == nil, consentGranted, !pendingDeletion, retryAction == .sameRequest, let attempt else { return }
    guard configured else { show(.unavailable); return }
    guard ContinuousClock.now < attempt.resendBefore else {
      retryAction = .newRequest
      self.attempt = nil
      show(.requestEnded)
      return
    }
    start(attempt)
  }

  private func start(_ attempt: Attempt) {
    self.attempt = attempt
    result = nil
    error = nil
    retryAction = nil
    working = true
    task = Task {
      defer {
        working = false
        task = nil
        if pendingDeletion { Task { await flushDeletion() } }
      }
      do {
        try Task.checkCancellation()
        let uid = try await service.prepareGuest(expectedUID: rememberedGuestID())
        // Save the original guest even if consent was revoked while Firebase enrolled it.
        defaults.set(uid, forKey: Key.guest)
        try Task.checkCancellation()
        guard consentGranted, !pendingDeletion else { return }
        try await service.ensureDeletionCredential(guestUID: uid)
        try Task.checkCancellation()
        guard consentGranted, !pendingDeletion else { return }
        let intent = try await service.draft(attempt.input, guestUID: uid)
        try Task.checkCancellation()
        guard consentGranted, !pendingDeletion else { return }
        self.attempt = nil
        result = Result(intent: intent, revision: attempt.revision, submittedAt: attempt.submittedAt)
      } catch {
        guard !Task.isCancelled, consentGranted, !pendingDeletion else { return }
        let issue = error as? CoachAIError ?? .unavailable
        switch issue {
        case .unavailable, .inProgress, .sessionExpired, .verificationFailed:
          retryAction = .sameRequest
        default:
          self.attempt = nil
          retryAction = .newRequest
        }
        show(issue)
      }
    }
  }

  func discardDraft() {
    if let task, consentGranted, !pendingDeletion {
      // A canceled network request may already have reached the provider.
      task.cancel()
      retryAction = .sameRequest
      show(.unavailable)
    }
    result = nil
    if retryAction == nil { error = nil }
  }

  /// Revocation takes effect locally even if the same guest cannot be reached until later.
  func revokeAndDelete() {
    defaults.set(true, forKey: Key.pending)
    pendingDeletion = true
    defaults.removeObject(forKey: Key.consent)
    consentGranted = false
    task?.cancel()
    attempt = nil
    retryAction = nil
    result = nil
    error = nil
    Task { await flushDeletion() }
  }

  func flushDeletion() async {
    guard pendingDeletion, task == nil, !clearing else { return }
    // A restart may have happened after the pending marker was saved but before consent was cleared.
    defaults.removeObject(forKey: Key.consent)
    clearing = true
    defer { clearing = false }
    do {
      if let owner = try rememberedGuestID() ?? service.currentGuestID() {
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

  private func rememberedGuestID() throws -> String? {
    try defaults.string(forKey: Key.guest) ?? service.rememberedGuestID()
  }

  private func show(_ issue: CoachAIError) { error = issue.localizedDescription }
}

#if DEBUG
@MainActor final class CoachAIFixtureService: CoachAIServicing {
  let configured = true
  private var uid: String?

  func rememberedGuestID() throws -> String? { uid }
  func currentGuestID() throws -> String? { uid }

  func prepareGuest(expectedUID: String?) async throws -> String {
    let value = expectedUID ?? "coach-fixture-guest"
    uid = value
    return value
  }

  func ensureDeletionCredential(guestUID: String) async throws {}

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
