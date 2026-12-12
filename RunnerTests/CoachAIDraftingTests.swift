import Foundation
import RunCore
import XCTest

@MainActor final class CoachAIDraftingTests: XCTestCase {
  func testRequestOnlyEncodesTheReviewedTextLanguageAndProtocolMetadata() throws {
    let request = try XCTUnwrap(CoachAIRequest(message: "  Create a 10K plan. \n", language: .german))
    let raw = try JSONEncoder().encode(request)
    let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
    XCTAssertEqual(Set(payload.keys), ["requestId", "message", "language", "consentVersion"])
    XCTAssertEqual(payload["message"] as? String, "Create a 10K plan.")
    XCTAssertEqual(payload["language"] as? String, "de")
    XCTAssertNil(CoachAIRequest(message: " ", language: .english))
    XCTAssertNil(CoachAIRequest(message: String(repeating: "🏃", count: 1_001), language: .english))
  }

  func testWireRejectsInvalidSelectorsUnsupportedActionsAndInvalidCalendarDates() throws {
    let twoTargets = #"{"type":"edit_plan","action":"skip","target":{"weekday":1,"relative":"next"},"moveTo":null,"durationMinutes":null}"#
    let unknownAction = #"{"type":"edit_plan","action":"increase_load","target":{"relative":"next"},"moveTo":null,"durationMinutes":null}"#
    let invalidWeekday = #"{"type":"create_plan","goal":"10k","availableWeekdays":[1,8]}"#
    for invalid in [twoTargets, unknownAction, invalidWeekday] {
      XCTAssertThrowsError(try decode(invalid))
    }
    XCTAssertNil(CoachAISelector.parseDate("2027-02-29", calendar: calendar))
    XCTAssertNil(CoachAISelector.parseDate("2027-+1-01", calendar: calendar))
    XCTAssertNotNil(CoachAISelector.parseDate("2028-02-29", calendar: calendar))
  }

  func testDraftConvertsISOWeekdaysAndLeavesTheActivePlanUnchanged() throws {
    let source = #"{"type":"create_plan","goal":"half_marathon","raceDate":null,"availableWeekdays":[1,3,7],"longRunWeekday":7,"minutesPerRun":65}"#
    guard case let .create(value) = try decode(source) else { return XCTFail("Expected create intent") }
    let setup = try XCTUnwrap(CoachAIDraftResolver.setup(value, calendar: calendar))
    XCTAssertEqual(setup.distance, .halfMarathon)
    XCTAssertEqual(setup.minutesByWeekday, [2: 65, 4: 65, 1: 65])
    XCTAssertEqual(setup.longDay, 1)

    let sourceEdit = #"{"type":"edit_plan","action":"shorten","target":{"relative":"next"},"moveTo":null,"durationMinutes":15}"#
    guard case let .edit(change) = try decode(sourceEdit) else { return XCTFail("Expected edit intent") }
    let plan = try CoachPlanEngine.generate(CoachPlanRequest(
      planID: UUID(), distance: .fiveK, startDate: now, raceDate: nil, timeZoneIdentifier: "UTC",
      availability: [1, 3, 5].map { CoachAvailability(weekday: $0, maximumMinutes: 60) },
      longRunWeekday: 1, baseline: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 100, longestRunMinutes: 40)))
    var state = CoachPlanState(plan: plan)
    let revision = CoachAIPlanRevision(plan)
    let first = try XCTUnwrap(plan.sessions.first)
    XCTAssertEqual(
      try CoachAIDraftResolver.edit(change, state: state, expected: revision, now: now),
      .shorten(first.id, 15))
    XCTAssertEqual(state.plan, plan)
    let second = try XCTUnwrap(plan.sessions.dropFirst().first)
    var reviews = CoachRunLinks()
    reviews.sessions[first.id] = CoachRunLink(runID: UUID())
    state.reviews = reviews
    XCTAssertEqual(
      try CoachAIDraftResolver.edit(change, state: state, expected: revision, now: now),
      .shorten(second.id, 15))
    let sourceRest = #"{"type":"edit_plan","action":"rest","target":{"relative":"next"},"moveTo":null,"durationMinutes":null}"#
    guard case let .edit(rest) = try decode(sourceRest) else { return XCTFail("Expected edit intent") }
    XCTAssertEqual(
      try CoachAIDraftResolver.edit(rest, state: state, expected: revision, now: now),
      .rest(second.id))
    state.prescribedRest = [second.id]
    let third = try XCTUnwrap(plan.sessions.dropFirst(2).first)
    XCTAssertEqual(
      try CoachAIDraftResolver.edit(rest, state: state, expected: revision, now: now),
      .rest(third.id))

    state.plan.revision += 1
    XCTAssertThrowsError(try CoachAIDraftResolver.edit(change, state: state, expected: revision, now: now)) {
      guard case CoachAIError.stale = $0 else { return XCTFail("Expected stale plan error") }
    }
  }

  func testConsentPrecedesEnrollmentAndDeletionNeverUsesAReplacementGuest() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    let model = CoachAIModel(service: service, defaults: defaults)
    let request = try XCTUnwrap(CoachAIRequest(message: "Fit a 5K plan around Sundays.", language: .english))
    let emptyPlan = CoachAIPlanRevision(nil)

    model.submit(request, revision: emptyPlan, allowNewConsent: false)
    XCTAssertEqual(service.enrollments, 0)
    XCTAssertFalse(model.consentGranted)
    model.submit(request, revision: emptyPlan, allowNewConsent: true)
    try await waitUntil { !model.working }
    XCTAssertEqual(service.messages, [request.message])
    XCTAssertEqual(service.events, ["enroll", "save original deletion credential", "draft"])
    XCTAssertNotNil(model.result)
    XCTAssertFalse(defaults.persistentDomain(forName: suite)?.values.contains {
      ($0 as? String) == request.message || ($0 as? String) == "Test follow-up"
    } ?? false)

    service.failDeletion = true
    model.revokeAndDelete()
    XCTAssertFalse(model.consentGranted)
    XCTAssertNil(model.result)
    try await waitUntil { !model.clearing && service.deletions.count == 1 }
    XCTAssertTrue(model.pendingDeletion)

    service.uid = "replacement"
    service.failDeletion = false
    await model.flushDeletion()
    XCTAssertEqual(service.deletions, ["original", "original"])
    XCTAssertFalse(model.pendingDeletion)
    XCTAssertEqual(service.uid, "replacement")
  }

  func testLostDeletionResponseRetriesOriginalCredentialAfterRelaunchAndFirebaseSessionLoss() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    let model = CoachAIModel(service: service, defaults: defaults)
    let request = try XCTUnwrap(CoachAIRequest(message: "Draft a 10K plan", language: .english))
    model.submit(request, revision: CoachAIPlanRevision(nil), allowNewConsent: true)
    try await waitUntil { !model.working }

    service.loseDeletionResponse = true
    model.revokeAndDelete()
    try await waitUntil { !model.clearing && service.deletions.count == 1 }
    XCTAssertTrue(model.pendingDeletion)
    XCTAssertFalse(model.consentGranted)
    XCTAssertNil(service.uid)

    let relaunched = CoachAIModel(service: service, defaults: defaults)
    XCTAssertTrue(relaunched.pendingDeletion)
    relaunched.submit(request, revision: CoachAIPlanRevision(nil), allowNewConsent: true)
    XCTAssertEqual(service.enrollments, 1)
    service.loseDeletionResponse = false
    await relaunched.flushDeletion()
    XCTAssertEqual(service.deletions, ["original", "original"])
    XCTAssertFalse(relaunched.pendingDeletion)
    XCTAssertFalse(relaunched.hasGuest)
  }

  func testDeletionFindsRestoredEnrollmentBeforeAnyLocalGuestMarker() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    service.uid = "restored"
    let model = CoachAIModel(service: service, defaults: defaults)
    XCTAssertTrue(model.hasGuest)
    model.revokeAndDelete()
    try await waitUntil { !model.pendingDeletion }
    XCTAssertEqual(service.deletions, ["restored"])
    XCTAssertFalse(model.hasGuest)
    XCTAssertEqual(service.enrollments, 0)
  }

  func testBuildWithoutGuestRegistrationHasNoCurrentGuestAndDoesNotQueueFreshDeletion() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let api = CoachGuestAPI(bundle: Bundle(for: Self.self))
    XCTAssertNil(try api.currentGuestID())

    let service = Service()
    service.configured = false
    let model = CoachAIModel(service: service, defaults: defaults)
    model.revokeAndDelete()
    try await waitUntil { !model.pendingDeletion }
    XCTAssertTrue(service.deletions.isEmpty)

    service.credentialUID = "original"
    service.failDeletion = true
    model.revokeAndDelete()
    try await waitUntil { !model.clearing && service.deletions.count == 1 }
    XCTAssertTrue(model.pendingDeletion)
    XCTAssertEqual(service.deletions, ["original"])
  }

  func testResumingInterruptedRevocationClearsPersistedConsent() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "coach.ai.deletionPending")
    defaults.set(CoachAIRequest.consentVersion, forKey: "coach.ai.consentVersion")
    let service = Service()
    service.uid = "restored"
    let model = CoachAIModel(service: service, defaults: defaults)
    XCTAssertFalse(model.consentGranted)

    await model.flushDeletion()
    let relaunched = CoachAIModel(service: service, defaults: defaults)
    XCTAssertFalse(relaunched.pendingDeletion)
    XCTAssertFalse(relaunched.consentGranted)
    XCTAssertEqual(service.deletions, ["restored"])
  }

  func testDraftWaitsForDeletionCredentialPersistence() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    service.failToSaveDeletionCredential = true
    let model = CoachAIModel(service: service, defaults: defaults)
    let request = try XCTUnwrap(CoachAIRequest(message: "Review a 10K plan", language: .english))
    model.submit(request, revision: CoachAIPlanRevision(nil), allowNewConsent: true)
    try await waitUntil { !model.working }
    XCTAssertTrue(service.requests.isEmpty)
    XCTAssertEqual(model.retryableRequest, request)
    service.failToSaveDeletionCredential = false
    model.retry()
    try await waitUntil { !model.working }
    XCTAssertEqual(service.requests, [request])
  }

  func testUncertainDraftRetryReusesApprovedRequestAndRequiresConfirmationForReplacement() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    service.draftFailures = [URLError(.networkConnectionLost), CoachAIError.inProgress, CoachAIError.alreadyCompleted]
    let model = CoachAIModel(service: service, defaults: defaults)
    let request = try XCTUnwrap(CoachAIRequest(message: "Draft a 10K plan", language: .german))
    let replacement = try XCTUnwrap(CoachAIRequest(message: request.message, language: .german))
    let revision = CoachAIPlanRevision(nil)

    model.submit(request, revision: revision, allowNewConsent: true)
    try await waitUntil { !model.working }
    model.discardDraft()
    XCTAssertEqual(model.retryableRequest, request)
    model.submit(replacement, revision: revision, allowNewConsent: false)
    XCTAssertEqual(service.requests, [request])
    model.retry()
    try await waitUntil { !model.working }
    XCTAssertEqual(model.error, CoachAIError.inProgress.localizedDescription)
    model.retry()
    try await waitUntil { !model.working }
    XCTAssertEqual(model.error, CoachAIError.alreadyCompleted.localizedDescription)
    XCTAssertEqual(model.retryAction, .newRequest)
    XCTAssertNil(model.retryableRequest)
    model.retry()
    model.submit(replacement, revision: revision, allowNewConsent: false)
    XCTAssertEqual(service.requests, [request, request, request])

    model.submit(replacement, revision: revision, allowNewConsent: false, confirmedNewRequest: true)
    try await waitUntil { !model.working }
    XCTAssertEqual(service.requests, [request, request, request, replacement])
    XCTAssertEqual(model.result?.revision, revision)
    XCTAssertNil(model.retryAction)
  }

  func testCoachTransportDistinguishesReceiptAndCredentialOutcomes() {
    let failures: [String: CoachAIError] = [
      "IN_PROGRESS": .inProgress, "COACH_COMPLETED": .alreadyCompleted, "COACH_REQUEST_ENDED": .requestEnded,
      "AUTH_EXPIRED": .sessionExpired, "AUTH_REVOKED": .guestSessionEnded, "APP_CHECK_INVALID": .verificationFailed,
    ]
    for (code, expected) in failures {
      let data = Data(#"{"error":{"code":"\#(code)"}}"#.utf8)
      XCTAssertEqual(CoachGuestAPI.failure(data, status: 409), expected)
    }
  }

  func testClosingDraftWhileWorkingRetainsSameRequestAndRequiresReplacementConfirmation() async throws {
    let suite = "Runner.CoachAI.Tests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let service = Service()
    service.pauseDraft = true
    let model = CoachAIModel(service: service, defaults: defaults)
    let request = try XCTUnwrap(CoachAIRequest(message: "Draft a 10K plan", language: .english))
    let replacement = try XCTUnwrap(CoachAIRequest(message: "Draft a 5K plan", language: .english))
    let revision = CoachAIPlanRevision(nil)

    model.submit(request, revision: revision, allowNewConsent: true)
    try await waitUntil { service.requests.count == 1 }
    model.discardDraft()
    try await waitUntil { !model.working }
    XCTAssertNil(model.result)
    XCTAssertEqual(model.retryableRequest, request)
    model.submit(replacement, revision: revision, allowNewConsent: false)
    XCTAssertEqual(service.requests, [request])

    service.pauseDraft = false
    model.retry()
    try await waitUntil { !model.working }
    XCTAssertEqual(service.requests, [request, request])
    XCTAssertNotNil(model.result)
  }

  private let now = Date(timeIntervalSince1970: 1_799_020_800)

  private var calendar: Calendar {
    var value = Calendar(identifier: .gregorian)
    value.timeZone = TimeZone(identifier: "UTC")!
    return value
  }

  private func decode(_ source: String) throws -> CoachAIIntent {
    try JSONDecoder().decode(CoachAIIntent.self, from: Data(source.utf8))
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<100 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("The Coach AI task did not settle")
  }

  @MainActor private final class Service: CoachAIServicing {
    var configured = true
    var uid: String?
    var credentialUID: String?
    var enrollments = 0
    var events: [String] = []
    var requests: [CoachAIRequest] = []
    var messages: [String] { requests.map(\.message) }
    var deletions: [String] = []
    var failDeletion = false
    var loseDeletionResponse = false
    var failToSaveDeletionCredential = false
    var pauseDraft = false
    var draftFailures: [Error] = []

    func rememberedGuestID() throws -> String? { credentialUID }
    func currentGuestID() throws -> String? { uid }

    func prepareGuest(expectedUID: String?) async throws -> String {
      enrollments += 1
      events.append("enroll")
      let original = expectedUID ?? "original"
      if let uid, uid != original { throw CoachAIError.guestSessionEnded }
      if uid == nil, expectedUID != nil { throw CoachAIError.guestSessionEnded }
      uid = original
      return original
    }

    func ensureDeletionCredential(guestUID: String) async throws {
      if failToSaveDeletionCredential { throw CoachAIError.unavailable }
      events.append("save \(guestUID) deletion credential")
      credentialUID = guestUID
    }

    func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent {
      events.append("draft")
      requests.append(input)
      if pauseDraft { try await Task.sleep(for: .seconds(60)) }
      if !draftFailures.isEmpty { throw draftFailures.removeFirst() }
      return .clarify("Test follow-up")
    }

    func delete(guestUID: String) async throws {
      deletions.append(guestUID)
      guard credentialUID == guestUID || uid == guestUID else { throw CoachAIError.guestSessionEnded }
      if failDeletion { throw CoachAIError.unavailable }
      if uid == guestUID { uid = nil }
      if loseDeletionResponse { throw URLError(.networkConnectionLost) }
      credentialUID = nil
    }
  }
}
