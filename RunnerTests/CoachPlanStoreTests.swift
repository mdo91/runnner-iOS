import Foundation
import RunCore
import XCTest

@MainActor final class CoachPlanStoreTests: XCTestCase {
  private let now = Date(timeIntervalSince1970: 1_799_020_800)

  private func plan(_ distance: CoachRaceDistance) throws -> CoachPlan {
    try CoachPlanEngine.generate(.init(
      planID: UUID(), distance: distance, startDate: now, raceDate: nil, timeZoneIdentifier: "Etc/UTC",
      availability: [1, 3, 5, 7].map { .init(weekday: $0, maximumMinutes: 120) }, longRunWeekday: 1,
      baseline: .init(runsPerWeek: 4, weeklyMinutes: 220, longestRunMinutes: 110)
    ))
  }

  func testEveryDefaultScheduleCanStartWithTheMinimumBaseline() throws {
    var setup = CoachSetupValues()
    for distance in CoachRaceDistance.allCases {
      setup.distance = distance
      let preset = try XCTUnwrap(distance.preset)
      let generated = try CoachPlanEngine.generate(.init(
        planID: UUID(), distance: distance, startDate: now, raceDate: nil, timeZoneIdentifier: "Etc/UTC",
        availability: setup.minutesByWeekday.map { .init(weekday: $0.key, maximumMinutes: $0.value) },
        longRunWeekday: setup.longDay, baseline: preset.minimum))
      XCTAssertEqual(generated.sessions.last?.week, preset.weeks)
      XCTAssertEqual(generated.sessions.last?.plannedDistanceMeters, distance.meters)
    }
  }

  func testChangingGoalPreservesCustomDaysAndLongRunChoice() {
    var setup = CoachSetupValues()
    setup.minutesByWeekday[3] = 50
    setup.distance = .marathon
    XCTAssertEqual(setup.minutesByWeekday, [1: 75, 3: 50, 5: 35])
    var other = CoachSetupValues(distance: .halfMarathon)
    let days = other.minutesByWeekday
    other.longDay = 5
    other.distance = .fiveK
    XCTAssertEqual(other.minutesByWeekday, days)
    XCTAssertEqual(other.longDay, 5)
  }

  func testAllDistancesPersistAndClearWithoutHealthOrAccount() throws {
    for distance in CoachRaceDistance.allCases {
      let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
      defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
      let created = try plan(distance)
      let store = CoachPlanStore(url: url, now: { self.now })
      XCTAssertNil(store.state)
      try store.start(created)
      let reopened = CoachPlanStore(url: url, now: { self.now })
      XCTAssertEqual(reopened.state?.plan, created)
      try reopened.clear()
      try reopened.clear()
      XCTAssertNil(CoachPlanStore(url: url).state)
    }
  }

  func testPreviewIsPureApplicationIsRevisionCheckedAndUndoSurvivesRelaunch() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let store = CoachPlanStore(url: url, now: { self.now })
    try store.start(created)
    let session = try XCTUnwrap(created.sessions.first(where: { $0.kind != .race }))
    let change = try store.preview(.skip(session.id))
    XCTAssertEqual(store.state?.plan, created)
    try store.apply(change)
    XCTAssertTrue(store.state?.skipped.contains(session.id) == true)
    XCTAssertThrowsError(try store.apply(change))
    let reopened = CoachPlanStore(url: url, now: { self.now })
    try reopened.undo()
    XCTAssertEqual(reopened.state?.plan.sessions, created.sessions)
    XCTAssertTrue(reopened.state?.skipped.isEmpty == true)
    XCTAssertThrowsError(try reopened.apply(change))
  }

  func testUnreadableFileIsRetainedUntilAnExplicitClear() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("coach-\(UUID())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("plan.json")
    let corrupt = Data("unreadable".utf8)
    try corrupt.write(to: url)
    let store = CoachPlanStore(url: url)
    XCTAssertNotNil(store.loadError)
    XCTAssertThrowsError(try store.start(plan(.tenK)))
    XCTAssertEqual(try Data(contentsOf: url), corrupt)
    try store.clear()
    XCTAssertNil(store.loadError)
  }

  func testWorkoutReviewSurvivesRelaunchAndUndoOfAnUnrelatedChange() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let store = CoachPlanStore(url: url, now: { self.now })
    try store.start(created)
    let first = try XCTUnwrap(created.sessions.first)
    let second = try XCTUnwrap(created.sessions.dropFirst().first)
    try store.apply(store.preview(.skip(first.id)))
    let pending = try store.preview(.skip(second.id))
    let run = RunData(start: now.addingTimeInterval(-3_600), end: now.addingTimeInterval(-1_800),
      duration: 1_800, distanceMeters: nil, source: "Fixture")
    let snapshot = RunAnalyticsSnapshot(runs: [run])
    try store.linkRun(run.id, sessionID: second.id, snapshot: snapshot)
    try store.recordEffort(7, sessionID: second.id)
    XCTAssertThrowsError(try store.apply(pending))
    XCTAssertThrowsError(try store.preview(.skip(second.id)))

    let reopened = CoachPlanStore(url: url, now: { self.now })
    try reopened.undo()
    XCTAssertEqual(reopened.state?.skipped, [])
    XCTAssertEqual(reopened.state?.reviews?.sessions[second.id], CoachRunLink(runID: run.id, effort: 7))
    try reopened.reconcileRuns(snapshot: .empty, deletedRunIDs: [])
    XCTAssertEqual(reopened.state?.reviews?.sessions[second.id]?.runID, run.id)
    try reopened.reconcileRuns(snapshot: .empty, deletedRunIDs: [run.id])
    XCTAssertNil(reopened.state?.reviews?.sessions[second.id])
  }

  func testAdjustmentCanBeUndoneButItsOldPreviewCannotBeAppliedAgain() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let missed = try XCTUnwrap(created.sessions.first)
    let store = CoachPlanStore(url: url, now: { missed.date })
    try store.start(created)
    try store.apply(store.preview(.skip(missed.id)))
    let current = try XCTUnwrap(store.state)
    let adjustment = try XCTUnwrap(CoachAdjustmentEngine.propose(
      plan: current.plan, links: .init(), skipped: current.skipped, edited: current.edited,
      snapshot: .empty, now: missed.date))

    let pending = try store.preview(adjustment)
    XCTAssertNil(store.state?.handledEvidence)
    try store.apply(pending)
    XCTAssertEqual(store.state?.handledEvidence, adjustment.evidence)
    XCTAssertThrowsError(try store.apply(pending))
    try store.undo()
    XCTAssertNil(store.state?.handledEvidence)
    XCTAssertEqual(store.state?.plan.sessions, current.plan.sessions)
    XCTAssertEqual(store.state?.skipped, [missed.id])
    XCTAssertThrowsError(try store.preview(adjustment))
  }

  func testCompletedTodayAndRestAreExcludedFromNextWorkoutAfterRelaunch() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let today = try XCTUnwrap(created.sessions.first)
    let rest = try XCTUnwrap(created.sessions.dropFirst().first)
    let following = try XCTUnwrap(created.sessions.dropFirst(2).first)
    var now = today.date.addingTimeInterval(3_600)
    let store = CoachPlanStore(url: url, now: { now })
    try store.start(created)
    let run = RunData(start: today.date, end: today.date.addingTimeInterval(1_800),
      duration: 1_800, distanceMeters: nil, source: "Fixture")
    try store.linkRun(run.id, sessionID: today.id, snapshot: .init(runs: [run]))
    XCTAssertEqual(store.state?.upcomingSessions(from: now).first, rest)
    try store.apply(store.preview(.rest(rest.id)))

    let reopened = CoachPlanStore(url: url, now: { now })
    XCTAssertEqual(reopened.state?.disposition(for: rest.id), .rest)
    XCTAssertTrue(reopened.state?.skipped.isEmpty == true)
    XCTAssertEqual(reopened.state?.reviews?.sessions[today.id]?.runID, run.id)
    XCTAssertEqual(reopened.state?.upcomingSessions(from: now).first, following)
    try reopened.undo()
    XCTAssertEqual(reopened.state?.upcomingSessions(from: now).first, rest)
    try reopened.apply(reopened.preview(.rest(rest.id)))

    now = try XCTUnwrap(coachCalendar(for: created).date(byAdding: .day, value: 1, to: rest.date))
    XCTAssertEqual(reopened.state?.upcomingSessions(from: now).first, following)
    XCTAssertThrowsError(try reopened.undo())
  }

  func testPreviewCannotChangeASessionAfterPlanLocalMidnight() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let session = try XCTUnwrap(created.sessions.first)
    let calendar = coachCalendar(for: created)
    let nextDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: session.date))
    var clock = nextDay.addingTimeInterval(-1)
    let store = CoachPlanStore(url: url, now: { clock })
    try store.start(created)
    let preview = try store.preview(.skip(session.id))

    clock = nextDay
    XCTAssertThrowsError(try store.apply(preview)) { error in
      guard case CoachLocalError.stale = error else { return XCTFail("Expected a stale preview") }
    }
    XCTAssertEqual(store.state?.plan, created)
    XCTAssertTrue(store.state?.skipped.isEmpty == true)
  }

  func testMatchUsesActualActivationTimeAfterRelaunch() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("coach-\(UUID())", isDirectory: true).appendingPathComponent("plan.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let created = try plan(.fiveK)
    let first = try XCTUnwrap(created.sessions.first)
    let duration = Double(try XCTUnwrap(first.plannedMinutes)) * 60
    let activation = first.date.addingTimeInterval(10 * 60 * 60)
    let before = activation.addingTimeInterval(-duration / 2)
    let after = activation.addingTimeInterval(duration)
    let old = RunData(start: before, end: before.addingTimeInterval(duration), duration: duration,
      distanceMeters: nil, source: "Fixture")
    let eligible = RunData(start: after, end: after.addingTimeInterval(duration), duration: duration,
      distanceMeters: nil, source: "Fixture")

    try CoachPlanStore(url: url, now: { activation }).start(created)
    let reopened = CoachPlanStore(url: url, now: { after.addingTimeInterval(duration * 2) })
    try reopened.reconcileRuns(snapshot: .init(runs: [old]), deletedRunIDs: [])
    XCTAssertNil(reopened.state?.reviews?.sessions[first.id])
    try reopened.reconcileRuns(snapshot: .init(runs: [old, eligible]), deletedRunIDs: [])
    XCTAssertEqual(reopened.state?.reviews?.sessions[first.id]?.runID, eligible.id)
  }
}
