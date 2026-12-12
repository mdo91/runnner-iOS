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
