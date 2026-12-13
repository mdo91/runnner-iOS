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
}
