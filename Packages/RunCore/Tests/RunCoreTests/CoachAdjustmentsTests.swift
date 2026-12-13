import Foundation
import XCTest
@testable import RunCore

final class CoachAdjustmentsTests: XCTestCase {
  func testExplicitSkipOffersOneEasierChangeWithoutRescheduling() {
    let missed = session(day: 2, kind: .easy)
    let quality = session(day: 5, kind: .quality)
    let long = session(day: 7, kind: .longRun)
    let plan = plan([missed, quality, long])
    let result = CoachAdjustmentEngine.propose(
      plan: plan, links: .init(), skipped: [missed.id], edited: [], snapshot: .empty, now: day(4))
    XCTAssertEqual(result?.sessionID, quality.id)
    XCTAssertEqual(result?.change, .easy)
    XCTAssertEqual(result?.evidence, .skipped(missed.date))
    XCTAssertEqual(plan.sessions, [missed, quality, long])
    XCTAssertNil(CoachAdjustmentEngine.propose(
      plan: plan, links: .init(), skipped: [missed.id], edited: [quality.id], snapshot: .empty,
      now: day(4), handledEvidence: result?.evidence))
  }

  func testMissedImportAloneDoesNotOfferAdjustmentAndFutureSkipIsNotEvidence() {
    let past = session(day: 1, kind: .easy)
    let future = session(day: 6, kind: .quality)
    let next = session(day: 7, kind: .longRun)
    let result = CoachAdjustmentEngine.propose(
      plan: plan([past, future, next]), links: .init(), skipped: [future.id],
      edited: [], snapshot: .empty, now: day(4))
    XCTAssertNil(result)
  }

  func testHardEasyRunOffersRestAndKeepsManualCompletedAndRaceSessions() {
    let recent = session(day: 2, kind: .easy)
    let edited = session(day: 4, kind: .quality)
    let completed = session(day: 5, kind: .easy)
    let candidate = session(day: 6, kind: .longRun)
    let race = session(day: 7, kind: .race)
    let highEffortRun = run(day: 2)
    let otherRun = run(day: 5)
    var links = CoachRunLinks()
    links.sessions[recent.id] = CoachRunLink(runID: highEffortRun.id, effort: 9)
    links.sessions[completed.id] = CoachRunLink(runID: otherRun.id)
    let result = CoachAdjustmentEngine.propose(
      plan: plan([recent, edited, completed, candidate, race]), links: links, skipped: [],
      edited: [edited.id], snapshot: .init(runs: [highEffortRun, otherRun]),
      now: day(5).addingTimeInterval(3_600))
    XCTAssertEqual(result?.sessionID, candidate.id)
    XCTAssertEqual(result?.change, .rest)
    XCTAssertEqual(result?.evidence, .highEffort(highEffortRun.start, score: 9))
  }

  func testWeekRecapSeparatesMissedEvidenceFromAwaitingMatches() throws {
    let linked = session(day: 1, kind: .easy)
    let skipped = session(day: 2, kind: .easy)
    let awaiting = session(day: 3, kind: .longRun)
    let upcoming = session(day: 6, kind: .quality)
    let completed = run(day: 1)
    var links = CoachRunLinks()
    links.sessions[linked.id] = CoachRunLink(runID: completed.id)
    let recap = try XCTUnwrap(CoachWeekRecap(
      plan: plan([linked, skipped, awaiting, upcoming]), links: links, skipped: [skipped.id],
      snapshot: .init(runs: [completed]), now: day(4)))
    XCTAssertEqual(recap.week, 1)
    XCTAssertEqual(recap.plannedCount, 4)
    XCTAssertEqual(recap.linkedCount, 1)
    XCTAssertEqual(recap.skippedCount, 1)
    XCTAssertEqual(recap.awaitingMatchCount, 1)
    XCTAssertEqual(recap.actualMovingMinutes, 30)
    XCTAssertEqual(recap.comparableRunCount, 0)
    XCTAssertNil(recap.paceChangePercent)
  }

  func testLateDuplicateRecordingsCountOnceWithoutDroppingEitherLink() throws {
    let first = session(day: 1, kind: .easy)
    let second = session(day: 2, kind: .easy)
    let third = session(day: 3, kind: .longRun)
    let original = run(day: 1)
    var duplicate = original
    duplicate.id = UUID()
    duplicate.sourceBundle = "different.writer"
    duplicate.start = duplicate.start.addingTimeInterval(10)
    duplicate.end = duplicate.end.addingTimeInterval(10)
    let different = run(day: 3)
    var links = CoachRunLinks()
    links.sessions[first.id] = CoachRunLink(runID: original.id, effort: 4)
    links.sessions[second.id] = CoachRunLink(runID: duplicate.id, effort: 7)
    links.sessions[third.id] = CoachRunLink(runID: different.id)
    let plan = plan([first, second, third])
    let complete = RunAnalyticsSnapshot(runs: [original, duplicate, different])
    let saved = CoachRunMatcher.reconcile(
      plan: plan, skipped: [], state: links, snapshot: complete, deletedRunIDs: [], now: day(4))
    XCTAssertEqual(saved.sessions, links.sessions)

    for snapshot in [complete, .init(runs: [duplicate, different])] {
      let recap = try XCTUnwrap(CoachWeekRecap(
        plan: plan, links: saved, skipped: [], snapshot: snapshot, now: day(4)))
      XCTAssertEqual(recap.linkedCount, 2)
      XCTAssertEqual(recap.duplicateLinkCount, 1)
      XCTAssertEqual(recap.actualMovingMinutes, 60)
      XCTAssertEqual(recap.awaitingMatchCount, 0)
    }

    var singleSource = saved
    singleSource.sessions.removeValue(forKey: second.id)
    let partial = try XCTUnwrap(CoachWeekRecap(
      plan: plan, links: singleSource, skipped: [], snapshot: .init(runs: [duplicate, different]), now: day(4)))
    XCTAssertEqual(partial.linkedCount, 2)
    XCTAssertEqual(partial.actualMovingMinutes, 60)
  }

  func testPrescribedRestIsExcludedFromTrainingTotalsAndNeverBecomesMissedEvidence() throws {
    let missed = session(day: 1, kind: .easy)
    let rest = session(day: 3, kind: .quality)
    let next = session(day: 5, kind: .longRun)
    let plan = plan([missed, rest, next])
    let recap = try XCTUnwrap(CoachWeekRecap(
      plan: plan, links: .init(), skipped: [missed.id], prescribedRest: [rest.id],
      snapshot: .empty, now: day(4)))
    XCTAssertEqual(recap.plannedCount, 2)
    XCTAssertEqual(recap.skippedCount, 1)
    XCTAssertEqual(recap.restCount, 1)
    XCTAssertEqual(recap.awaitingMatchCount, 0)
    XCTAssertNil(CoachAdjustmentEngine.propose(
      plan: plan, links: .init(), skipped: [missed.id], prescribedRest: [rest.id], edited: [],
      snapshot: .empty, now: day(4), handledEvidence: .skipped(missed.date)))
  }

  func testDuplicateHistoryDoesNotEstablishPaceTrendUntilFiveDistinctRuns() throws {
    let currentSession = session(day: 6, kind: .easy)
    let training = plan([currentSession])
    let current = measuredRun(day: 6)
    let distinct = (1...4).map(measuredRun(day:))
    var duplicate = distinct[0]
    duplicate.id = UUID()
    duplicate.sourceBundle = "different.writer"
    var links = CoachRunLinks()
    links.sessions[currentSession.id] = CoachRunLink(runID: current.id)
    let snapshot = RunAnalyticsSnapshot(runs: distinct + [duplicate, current])
    let recap = try XCTUnwrap(CoachWeekRecap(
      plan: training, links: links, skipped: [], snapshot: snapshot, now: day(7)))
    XCTAssertEqual(recap.comparableRunCount, 4)
    XCTAssertNil(recap.paceChangePercent)

    let fullSnapshot = RunAnalyticsSnapshot(runs: snapshot.runs + [measuredRun(day: 5)])
    let eligible = try XCTUnwrap(CoachWeekRecap(
      plan: training, links: links, skipped: [], snapshot: fullSnapshot, now: day(7)))
    XCTAssertEqual(eligible.comparableRunCount, 5)
    XCTAssertNotNil(eligible.paceChangePercent)
  }

  private func measuredRun(day number: Int) -> RunData {
    var result = run(day: number)
    result.heartRate = stride(from: 0, to: Int(result.duration), by: 20).map {
      .init(start: result.start.addingTimeInterval(Double($0)), value: 145)
    }
    return result
  }

  private func day(_ number: Int) -> Date {
    Date(timeIntervalSince1970: Double(number * 86_400))
  }

  private func session(day number: Int, kind: CoachSessionKind) -> CoachSession {
    CoachSession(
      id: UUID(), week: 1, phase: .build, date: day(number), kind: kind,
      steps: [CoachWorkoutStep(kind: .run, minutes: 40, effort: kind == .quality ? .hard : .easy)])
  }

  private func run(day number: Int) -> RunData {
    RunData(
      start: day(number), end: day(number).addingTimeInterval(1_800), duration: 1_800,
      distanceMeters: 5_000, source: "Fixture")
  }

  private func plan(_ sessions: [CoachSession]) -> CoachPlan {
    CoachPlan(
      request: CoachPlanRequest(
        planID: UUID(), distance: .fiveK, startDate: day(1), raceDate: nil,
        timeZoneIdentifier: "UTC", availability: [], longRunWeekday: 1,
        baseline: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 90, longestRunMinutes: 40)),
      templateVersion: 1, startDate: day(1), goalDate: day(49), revision: 0, sessions: sessions)
  }
}
