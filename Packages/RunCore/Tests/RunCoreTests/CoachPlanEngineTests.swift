import Foundation
import XCTest
@testable import RunCore

final class CoachPlanEngineTests: XCTestCase {
  func testShortPlansAreDeterministicAndRespectTheRunnerSchedule() throws {
    for distance in [CoachRaceDistance.fiveK, .tenK] {
      let preset = try XCTUnwrap(distance.preset)
      let request = input(distance: distance)
      let plan = try CoachPlanEngine.generate(request)
      XCTAssertEqual(plan, try CoachPlanEngine.generate(request))
      XCTAssertEqual(plan, try JSONDecoder().decode(CoachPlan.self, from: JSONEncoder().encode(plan)))
      XCTAssertEqual(Set(plan.sessions.map(\.id)).count, plan.sessions.count)
      XCTAssertEqual(Set(plan.sessions.map(\.date)).count, plan.sessions.count)
      XCTAssertEqual(plan.sessions.last?.week, preset.weeks)
      XCTAssertEqual(plan.sessions.last?.plannedDistanceMeters, distance.meters)
      XCTAssertEqual(plan.sessions.last?.date, plan.goalDate)
      XCTAssertEqual(plan.sessions.last?.kind, .race)
      XCTAssertEqual(plan.sessions.first?.phase, .build)

      let capacity = Dictionary(uniqueKeysWithValues: request.availability.map {
        ($0.weekday, $0.maximumMinutes)
      })
      for session in plan.sessions.dropLast() {
        let weekday = calendar.component(.weekday, from: session.date)
        let maximum = try XCTUnwrap(capacity[weekday])
        let minutes = try XCTUnwrap(session.plannedMinutes)
        XCTAssertLessThanOrEqual(minutes, maximum)
        if session.kind == .longRun { XCTAssertEqual(weekday, request.longRunWeekday) }
        if session.kind == .quality {
          XCTAssertTrue((2...5).contains(abs(weekday - request.longRunWeekday)))
          XCTAssertEqual(session.steps.map(\.kind), [.warmUp, .run, .recovery, .run, .coolDown])
        }
        if session.phase != .build { XCTAssertNotEqual(session.kind, .quality) }
      }
      XCTAssertTrue(plan.sessions.contains { $0.kind == .quality })
      let training = plan.sessions.dropLast()
      let phaseVolumes = Dictionary(grouping: training, by: \.week).mapValues {
        $0.compactMap(\.plannedMinutes).reduce(0, +)
      }
      XCTAssertLessThanOrEqual(try XCTUnwrap(phaseVolumes[1]), request.baseline.weeklyMinutes)
      XCTAssertLessThan(try XCTUnwrap(phaseVolumes[4]), try XCTUnwrap(phaseVolumes[3]))
      XCTAssertLessThan(
        try XCTUnwrap(phaseVolumes[preset.weeks]), try XCTUnwrap(phaseVolumes[preset.weeks - 1]))
    }
  }

  func testRaceDateAnchorsTheBlockAcrossTheDaylightSavingChange() throws {
    let race = calendar.date(from: DateComponents(year: 2027, month: 4, day: 26, hour: 9))!
    let request = input(raceDate: race)
    let plan = try CoachPlanEngine.generate(request)

    XCTAssertEqual(plan.goalDate, calendar.startOfDay(for: race))
    XCTAssertEqual(calendar.dateComponents([.day], from: plan.startDate, to: plan.goalDate).day, 55)
    XCTAssertNotEqual(plan.goalDate.timeIntervalSince(plan.startDate), Double(55 * 86_400))
    XCTAssertTrue(plan.sessions.allSatisfy { calendar.component(.hour, from: $0.date) == 0 })
    XCTAssertTrue(plan.sessions.dropLast().allSatisfy {
      calendar.dateComponents([.day], from: $0.date, to: plan.goalDate).day! >= 2
    })
  }

  func testRejectsConflictingCapacityBelowMinimumBaselineAndTooSoonRace() throws {
    let insufficient = CoachBaseline(runsPerWeek: 3, weeklyMinutes: 59, longestRunMinutes: 25)
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(baseline: insufficient))) {
      XCTAssertEqual($0 as? CoachPlanError, .insufficientBaseline(required: CoachRaceDistance.fiveK.preset!.minimum))
    }
    let duplicatedDay = [
      CoachAvailability(weekday: 2, maximumMinutes: 40),
      CoachAvailability(weekday: 2, maximumMinutes: 40),
      CoachAvailability(weekday: 7, maximumMinutes: 60),
    ]
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(availability: duplicatedDay))) {
      XCTAssertEqual($0 as? CoachPlanError, .invalidAvailability)
    }
    let shortRace = calendar.date(byAdding: .day, value: 30, to: startDate)!
    let earliest = calendar.date(byAdding: .day, value: 55, to: startDate)!
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(raceDate: shortRace))) {
      XCTAssertEqual($0 as? CoachPlanError, .raceDateTooSoon(earliest: earliest))
    }
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(timeZone: "Unknown/Zones"))) {
      XCTAssertEqual($0 as? CoachPlanError, .invalidTimeZone)
    }
  }

  func testBaselineDeduplicatesWorkoutsWithAnotherRecordingBetweenTheirStartTimes() {
    let now = calendar.date(byAdding: .hour, value: 20, to: startDate)!
    let runs = [
      workout(daysAgo: 0, minutes: 30), workout(daysAgo: 2, minutes: 25),
      workout(daysAgo: 7, minutes: 30), workout(daysAgo: 7, minutes: 5, offset: 15),
      workout(daysAgo: 9, minutes: 10),
      workout(daysAgo: 14, minutes: 35), workout(daysAgo: 17, minutes: 25),
    ]
    let duplicate = workout(daysAgo: 7, minutes: 30, offset: 30)
    let expected = CoachBaseline(runsPerWeek: 2, weeklyMinutes: 50, longestRunMinutes: 35)

    XCTAssertEqual(CoachPlanEngine.suggestBaseline(from: runs, now: now, calendar: calendar), expected)
    XCTAssertEqual(CoachPlanEngine.suggestBaseline(from: runs + [duplicate], now: now, calendar: calendar), expected)
  }

  func testBaselineRequiresThreeRecentBucketsAndIgnoresNoiseAndDuplicateWorkouts() {
    let now = calendar.date(byAdding: .hour, value: 20, to: startDate)!
    let valid = [
      workout(daysAgo: 0, minutes: 30), workout(daysAgo: 2, minutes: 25),
      workout(daysAgo: 7, minutes: 30), workout(daysAgo: 9, minutes: 25),
      workout(daysAgo: 14, minutes: 35), workout(daysAgo: 17, minutes: 25),
    ]
    let duplicates = [valid[0], workout(daysAgo: 0, minutes: 30)]
    let excluded = [
      workout(daysAgo: 28, minutes: 99), workout(daysAgo: -1, minutes: 70),
      workout(daysAgo: 5, minutes: 0),
    ]
    XCTAssertEqual(
      CoachPlanEngine.suggestBaseline(from: valid + duplicates + excluded, now: now, calendar: calendar),
      CoachBaseline(runsPerWeek: 2, weeklyMinutes: 55, longestRunMinutes: 35))
    XCTAssertNil(CoachPlanEngine.suggestBaseline(from: Array(valid.prefix(4)), now: now, calendar: calendar))
    XCTAssertNil(CoachPlanEngine.suggestBaseline(from: excluded, now: now, calendar: calendar))
  }

  private var calendar: Calendar {
    var result = Calendar(identifier: .gregorian)
    result.timeZone = TimeZone(identifier: "America/New_York")!
    return result
  }

  private var startDate: Date {
    calendar.date(from: DateComponents(year: 2027, month: 2, day: 26))!
  }

  private func input(
    distance: CoachRaceDistance = .fiveK, raceDate: Date? = nil,
    timeZone: String = "America/New_York",
    availability: [CoachAvailability]? = nil,
    baseline: CoachBaseline = CoachBaseline(runsPerWeek: 3, weeklyMinutes: 100, longestRunMinutes: 45)
  ) -> CoachPlanRequest {
    CoachPlanRequest(
      planID: UUID(uuidString: "c3727746-9ae2-499f-8ccf-c5e22294acf2")!, distance: distance,
      startDate: startDate, raceDate: raceDate, timeZoneIdentifier: timeZone,
      availability: availability ?? [
        CoachAvailability(weekday: 2, maximumMinutes: 45),
        CoachAvailability(weekday: 4, maximumMinutes: 45),
        CoachAvailability(weekday: 7, maximumMinutes: 60),
      ],
      longRunWeekday: 7, baseline: baseline)
  }

  private func workout(daysAgo: Int, minutes: Int, offset: TimeInterval = 0) -> RunData {
    let day = calendar.date(byAdding: .day, value: -daysAgo, to: startDate)!
    let start = calendar.date(byAdding: .hour, value: 10, to: day)!
      .addingTimeInterval(offset)
    let duration = Double(minutes * 60)
    return RunData(
      start: start, end: start.addingTimeInterval(duration), duration: duration, distanceMeters: nil,
      source: "Test recorder")
  }
}
