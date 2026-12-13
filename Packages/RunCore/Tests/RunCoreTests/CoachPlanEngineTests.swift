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

  func testEndurancePlansIncludeProgressionRecoveryAndAnUnbrokenTaper() throws {
    let expectations: [(CoachRaceDistance, Int, Int, CoachBaseline)] = [
      (.halfMarathon, 12, 2, CoachBaseline(runsPerWeek: 3, weeklyMinutes: 150, longestRunMinutes: 65)),
      (.marathon, 18, 3, CoachBaseline(runsPerWeek: 4, weeklyMinutes: 210, longestRunMinutes: 105)),
    ]
    for (distance, weeks, taper, baseline) in expectations {
      let preset = try XCTUnwrap(distance.preset)
      XCTAssertEqual(preset.minimum, baseline)
      let raceDate = calendar.date(byAdding: .day, value: weeks * 7 - 1, to: startDate)!
      let request = input(
        distance: distance, raceDate: raceDate, availability: enduranceAvailability, baseline: baseline)
      let plan = try CoachPlanEngine.generate(request)
      let training = plan.sessions.dropLast()
      let byWeek = Dictionary(grouping: training, by: \.week)
      let minutes = byWeek.mapValues { $0.compactMap(\.plannedMinutes).reduce(0, +) }
      let longRuns = training.filter { $0.kind == .longRun && $0.phase == .build }

      XCTAssertEqual(plan.goalDate, raceDate)
      XCTAssertEqual(plan.sessions.last?.week, weeks)
      XCTAssertEqual(plan.sessions.last?.plannedDistanceMeters, distance.meters)
      XCTAssertEqual(Set(training.filter { $0.phase == .taper }.map(\.week)), Set((weeks - taper + 1)...weeks))
      XCTAssertEqual(byWeek[4]?.first?.phase, .recovery)
      XCTAssertLessThan(try XCTUnwrap(minutes[4]), try XCTUnwrap(minutes[3]))
      XCTAssertGreaterThan(
        try XCTUnwrap(longRuns.last?.plannedMinutes), try XCTUnwrap(longRuns.first?.plannedMinutes))
      XCTAssertLessThanOrEqual(
        longRuns.compactMap(\.plannedMinutes).max() ?? 0, preset.maximumLongRunMinutes)
      XCTAssertLessThanOrEqual(minutes.values.max() ?? 0, preset.maximumWeeklyMinutes)
      for week in (weeks - taper + 1)...weeks {
        XCTAssertLessThan(try XCTUnwrap(minutes[week]), try XCTUnwrap(minutes[week - 1]))
        XCTAssertTrue(byWeek[week]?.allSatisfy { $0.kind != .quality } ?? false)
      }
    }
  }

  func testMarathonRequiresARecentLongRunFourAvailableDaysAndTheFullLeadTime() throws {
    let minimum = try XCTUnwrap(CoachRaceDistance.marathon.preset?.minimum)
    let shortLongRun = CoachBaseline(runsPerWeek: 4, weeklyMinutes: 210, longestRunMinutes: 104)
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(
      distance: .marathon, availability: enduranceAvailability, baseline: shortLongRun))
    ) {
      XCTAssertEqual($0 as? CoachPlanError, .insufficientBaseline(required: minimum))
    }
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(
      distance: .marathon, availability: Array(enduranceAvailability.dropFirst()), baseline: minimum))
    ) {
      XCTAssertEqual($0 as? CoachPlanError, .invalidAvailability)
    }
    let shortRace = calendar.date(byAdding: .day, value: 16 * 7, to: startDate)!
    let earliest = calendar.date(byAdding: .day, value: 18 * 7 - 1, to: startDate)!
    XCTAssertThrowsError(try CoachPlanEngine.generate(input(
      distance: .marathon, raceDate: shortRace, availability: enduranceAvailability, baseline: minimum))
    ) {
      XCTAssertEqual($0 as? CoachPlanError, .raceDateTooSoon(earliest: earliest))
    }
  }

  private var enduranceAvailability: [CoachAvailability] {
    [
      CoachAvailability(weekday: 2, maximumMinutes: 75),
      CoachAvailability(weekday: 4, maximumMinutes: 75),
      CoachAvailability(weekday: 6, maximumMinutes: 90),
      CoachAvailability(weekday: 7, maximumMinutes: 180),
    ]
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
