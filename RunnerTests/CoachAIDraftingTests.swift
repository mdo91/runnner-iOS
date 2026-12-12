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
    await model.flushDeletion()
    XCTAssertEqual(service.deletions, ["original"])
    XCTAssertTrue(model.pendingDeletion)
    model.submit(request, revision: emptyPlan, allowNewConsent: true)
    XCTAssertEqual(service.enrollments, 1)

    service.uid = "original"
    service.failDeletion = false
    await model.flushDeletion()
    XCTAssertEqual(service.deletions, ["original", "original"])
    XCTAssertFalse(model.pendingDeletion)
    XCTAssertFalse(model.hasGuest)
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
    let configured = true
    var uid: String?
    var enrollments = 0
    var messages: [String] = []
    var deletions: [String] = []
    var failDeletion = false

    func currentGuestID() throws -> String? { uid }

    func prepareGuest(expectedUID: String?) async throws -> String {
      enrollments += 1
      let original = expectedUID ?? "original"
      uid = original
      return original
    }

    func draft(_ input: CoachAIRequest, guestUID: String) async throws -> CoachAIIntent {
      messages.append(input.message)
      return .clarify("Test follow-up")
    }

    func delete(guestUID: String) async throws {
      deletions.append(guestUID)
      if failDeletion { throw CoachAIError.unavailable }
      uid = nil
    }
  }
}
