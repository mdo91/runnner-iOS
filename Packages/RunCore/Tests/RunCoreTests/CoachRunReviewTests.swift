import Foundation
import XCTest
@testable import RunCore

final class CoachRunReviewTests: XCTestCase {
  private let calendar: Calendar = {
    var result = Calendar(identifier: .gregorian)
    result.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    return result
  }()

  func testUniqueSummaryRunMatchesOnThePlanDayAcrossMidnightUTC() {
    let session = workout(day: 8)
    let expected = run(day: 8, hour: 23, minutes: 29)
    let other = run(day: 8, hour: 10, minutes: 60)
    let snapshot = RunAnalyticsSnapshot(runs: [other, expected])
    let result = reconcile([session], snapshot)
    let link = result.sessions[session.id]
    XCTAssertEqual(link?.runID, expected.id)
    let review = link.flatMap { CoachSessionReview(session: session, link: $0, snapshot: snapshot) }
    XCTAssertEqual(review?.plannedMinutes, 30)
    XCTAssertEqual(review?.actualMovingMinutes, 29)
    XCTAssertNil(review?.actualDistanceMeters)
    XCTAssertNil(review?.averagePaceSecondsPerKm)
    XCTAssertEqual(reconcile([session], snapshot, state: result), result)
  }

  func testAmbiguousAndSkippedSessionsStayUnlinked() {
    let session = workout(day: 8)
    let duplicateSession = workout(day: 8)
    let matching = run(day: 8, hour: 10, minutes: 33)
    let additional = run(day: 8, hour: 15, minutes: 29)
    XCTAssertTrue(reconcile([session], .init(runs: [matching, additional])).sessions.isEmpty)
    XCTAssertTrue(reconcile([session, duplicateSession], .init(runs: [matching])).sessions.isEmpty)
    XCTAssertTrue(reconcile([session], .init(runs: [matching]), skipped: [session.id]).sessions.isEmpty)
  }

  func testManualOffDayLinkCountsCrossWriterDuplicatesOnce() {
    let first = workout(day: 7)
    let second = workout(day: 9)
    let original = run(day: 8, hour: 10, minutes: 25)
    var copy = run(day: 8, hour: 10, minutes: 26)
    copy.sourceBundle = "second.HealthKit.writer"
    let snapshot = RunAnalyticsSnapshot(runs: [original, copy])
    let initial = reconcile([first, second], snapshot)
    XCTAssertTrue(initial.sessions.isEmpty)
    let linked = CoachRunMatcher.linkManually(
      runID: original.id, sessionID: first.id, state: initial, snapshot: snapshot, now: day(10))
    XCTAssertEqual(linked?.sessions[first.id]?.runID, original.id)
    XCTAssertEqual(
      CoachRunMatcher.manualCandidates(for: second.id, state: linked!, snapshot: snapshot, now: day(10)),
      [])
    XCTAssertNil(CoachRunMatcher.linkManually(
      runID: copy.id, sessionID: second.id, state: linked!, snapshot: snapshot, now: day(10)))
  }

  func testPersistedFootprintReservesACrossWriterCopyWhileOriginalIsMissing() throws {
    let first = workout(day: 8)
    let second = workout(day: 9)
    let original = run(day: 8, hour: 10, minutes: 30)
    var duplicate = run(day: 8, hour: 10, minutes: 30)
    duplicate.sourceBundle = "other.HealthKit.writer"
    let linked = reconcile([first, second], .init(runs: [original]))
    XCTAssertEqual(linked.sessions[first.id]?.runID, original.id)

    let stored = try JSONDecoder().decode(CoachRunLinks.self, from: JSONEncoder().encode(linked))
    let partial = RunAnalyticsSnapshot(runs: [duplicate])
    XCTAssertTrue(CoachRunMatcher.manualCandidates(
      for: second.id, state: stored, snapshot: partial, now: day(10)).isEmpty)
    XCTAssertNil(CoachRunMatcher.linkManually(
      runID: duplicate.id, sessionID: second.id, state: stored, snapshot: partial, now: day(10)))
    XCTAssertEqual(reconcile([first, second], partial, state: stored), stored)

    let full = RunAnalyticsSnapshot(runs: [original, duplicate])
    XCTAssertEqual(reconcile([first, second], full, state: stored), stored)
  }

  func testLateMetricsUpdateReviewAndEmptyReadDiffersFromDeletion() throws {
    let session = workout(day: 8)
    var completed = run(day: 8, hour: 10, minutes: 32)
    var links = reconcile([session], .init(runs: [completed]))
    links.recordEffort(8, sessionID: session.id)
    let link = try XCTUnwrap(links.sessions[session.id])
    XCTAssertEqual(reconcile([session], .empty, state: links), links)
    completed.distanceMeters = 5_000
    completed.perceivedEffort = 6
    let enriched = RunAnalyticsSnapshot(runs: [completed])
    let review = CoachSessionReview(session: session, link: link, snapshot: enriched)
    XCTAssertEqual(review?.actualDistanceMeters, 5_000)
    XCTAssertEqual(review?.checkedInEffort, 8)
    XCTAssertEqual(review?.recordedEffort, 6)

    let deleted = reconcile([session], .empty, state: links, deleted: [completed.id])
    XCTAssertNil(deleted.sessions[session.id])
    XCTAssertTrue(deleted.excludedFromAutoLink.contains(session.id))
    let later = run(day: 8, hour: 14, minutes: 30)
    XCTAssertTrue(reconcile([session], .init(runs: [later]), state: deleted).sessions.isEmpty)
  }

  func testRaceMatchesByDistanceAndIgnoresAnUnfinishedRun() {
    var race = workout(day: 8)
    race.kind = .race
    race.steps = [CoachWorkoutStep(kind: .run, distanceMeters: 5_000, effort: .steady)]
    var completed = run(day: 8, hour: 7, minutes: 23)
    completed.distanceMeters = 5_050
    var unfinished = run(day: 8, hour: 11, minutes: 24)
    unfinished.distanceMeters = 5_000
    let result = CoachRunMatcher.reconcile(
      plan: plan([race]), skipped: [], state: .init(),
      snapshot: .init(runs: [unfinished, completed]), deletedRunIDs: [], now: day(8, hour: 10))
    XCTAssertEqual(result.sessions[race.id]?.runID, completed.id)
  }

  private func day(_ date: Int, hour: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 3, day: date, hour: hour))!
  }

  private func workout(day date: Int) -> CoachSession {
    CoachSession(
      id: UUID(), week: 1, phase: .build, date: day(date), kind: .easy,
      steps: [CoachWorkoutStep(kind: .run, minutes: 30, effort: .easy)])
  }

  private func run(day date: Int, hour: Int, minutes: Int) -> RunData {
    let start = day(date, hour: hour)
    let seconds = Double(minutes * 60)
    return RunData(
      start: start, end: start.addingTimeInterval(seconds), duration: seconds,
      distanceMeters: nil, source: "Fixture")
  }

  private func plan(_ sessions: [CoachSession]) -> CoachPlan {
    CoachPlan(
      request: CoachPlanRequest(
        planID: UUID(), distance: .fiveK, startDate: day(6), raceDate: nil,
        timeZoneIdentifier: calendar.timeZone.identifier, availability: [], longRunWeekday: 1,
        baseline: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 90, longestRunMinutes: 30)),
      templateVersion: 1, startDate: day(6), goalDate: day(24), revision: 0, sessions: sessions)
  }

  private func reconcile(
    _ sessions: [CoachSession], _ snapshot: RunAnalyticsSnapshot, state: CoachRunLinks = .init(),
    skipped: Set<UUID> = [], deleted: Set<UUID> = []
  ) -> CoachRunLinks {
    CoachRunMatcher.reconcile(
      plan: plan(sessions), skipped: skipped, state: state, snapshot: snapshot,
      deletedRunIDs: deleted, now: day(10))
  }
}
