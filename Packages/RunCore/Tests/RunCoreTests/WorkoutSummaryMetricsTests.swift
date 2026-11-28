import Foundation
import XCTest
@testable import RunCore

final class WorkoutSummaryMetricsTests: XCTestCase {
  let start = Date(timeIntervalSince1970: 1_700_000_000)
  func makeWorkout() -> RunData {
    RunData(start: start, end: start.addingTimeInterval(120), duration: 120,
      distanceMeters: 400, source: "Test")
  }
  func testFullWorkoutAggregatesTakePrecedenceOverSparseSamplesWithoutFillingSplits() {
    var value = makeWorkout()
    value.averagePowerWatts = 184
    value.averageCadenceStepsPerMinute = 171
    value.recordedAverageHeartRate = 131
    value.recordedMaxHeartRate = 153
    value.dynamics["HKQuantityTypeIdentifierRunningPower"] = [
      TimedValue(start: start, end: start.addingTimeInterval(10), value: 250)
    ]
    value.dynamics["HKQuantityTypeIdentifierStepCount"] = [
      TimedValue(start: start, end: start.addingTimeInterval(10), value: 31)
    ]
    value.heartRate = [TimedValue(start: start, value: 150)]
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value), 184)
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value), 171)
    let metrics = RunCalculator.metrics(value)
    XCTAssertEqual(metrics.averageHeartRate, 131)
    XCTAssertEqual(metrics.maxHeartRate, 153)
    XCTAssertEqual(metrics.heartRateCoverage, 0.25, accuracy: 0.001)
    // Split measurements retain their own data and never inherit the overall average.
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value, from: start,
      to: start.addingTimeInterval(10)), 250)
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value, from: start,
      to: start.addingTimeInterval(10)), 186)
    XCTAssertNil(WorkoutSummaryMetrics.averagePower(value, from: start.addingTimeInterval(60), to: value.end))
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(value, from: start.addingTimeInterval(60), to: value.end))
  }
  func testInvalidWorkoutAggregatesFallBackToValidRecordedSamples() {
    var value = makeWorkout()
    value.averagePowerWatts = .infinity
    value.averageCadenceStepsPerMinute = .nan
    value.recordedAverageHeartRate = 0
    value.recordedMaxHeartRate = 500
    value.dynamics["HKQuantityTypeIdentifierRunningPower"] = [TimedValue(start: start,
      end: start.addingTimeInterval(10), value: 250)]
    value.dynamics["HKQuantityTypeIdentifierStepCount"] = [TimedValue(start: start,
      end: value.end, value: 372)]
    value.heartRate = [TimedValue(start: start, value: 150)]
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value), 250)
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value), 186)
    XCTAssertEqual(RunCalculator.metrics(value).averageHeartRate, 150)
    XCTAssertEqual(RunCalculator.metrics(value).maxHeartRate, 150)
  }
  func testPowerWeightsOnlyRecordedTimeAndDoesNotFillLongSensorGaps() {
    var value = makeWorkout()
    value.dynamics["HKQuantityTypeIdentifierRunningPower"] = [
      TimedValue(start: start, value: 100),
      TimedValue(start: start.addingTimeInterval(100), value: 200)
    ]
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value)!, 140, accuracy: 0.001)
    XCTAssertNil(WorkoutSummaryMetrics.averagePower(value,
      from: start.addingTimeInterval(50), to: start.addingTimeInterval(90)))
  }
  func testPowerIntervalCanContributeToAContainedSplitWithoutFillingBeyondItsEnd() {
    var value = makeWorkout()
    value.dynamics["HKQuantityTypeIdentifierRunningPower"] = [TimedValue(start: start,
      end: start.addingTimeInterval(90), value: 180)]
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value,
      from: start.addingTimeInterval(60), to: value.end), 180)
    XCTAssertNil(WorkoutSummaryMetrics.averagePower(value,
      from: start.addingTimeInterval(95), to: value.end))
  }
  func testCadenceUsesStepIntervalsAndExcludesPauses() {
    var value = makeWorkout()
    value.pauses = [Pause(start: start.addingTimeInterval(30), end: start.addingTimeInterval(60))]
    value.dynamics["HKQuantityTypeIdentifierStepCount"] = [
      TimedValue(start: start, end: start.addingTimeInterval(60), value: 180),
      TimedValue(start: start.addingTimeInterval(60), end: value.end, value: 180)
    ]
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value)!, 180, accuracy: 0.001)
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value, from: start.addingTimeInterval(60), to: value.end)!, 180, accuracy: 0.001)
    value.dynamics["HKQuantityTypeIdentifierStepCount"] = nil
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(value))
  }
  func testRecordedSummaryFallbackAndLegacyWorkoutDecode() throws {
    var value = makeWorkout()
    value.averagePowerWatts = 180
    value.averageCadenceStepsPerMinute = 170
    value.recordedAverageHeartRate = 130
    value.recordedMaxHeartRate = 150
    value.recordedElevationGainMeters = 7
    XCTAssertEqual(WorkoutSummaryMetrics.averagePower(value), 180)
    XCTAssertEqual(WorkoutSummaryMetrics.averageCadence(value), 170)
    XCTAssertEqual(RunCalculator.metrics(value).averageHeartRate, 130)
    XCTAssertEqual(RunCalculator.metrics(value).maxHeartRate, 150)
    XCTAssertEqual(RunCalculator.metrics(value).elevationGainMeters, 7)
    let old = makeWorkout()
    var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String:Any])
    for key in ["totalEnergyKcal","recordedElevationGainMeters","averagePowerWatts","averageCadenceStepsPerMinute","perceivedEffort","recordedAverageHeartRate","recordedMaxHeartRate","postWorkoutHeartRate"] { payload.removeValue(forKey: key) }
    let decoded = try JSONDecoder().decode(RunData.self, from: JSONSerialization.data(withJSONObject: payload))
    XCTAssertEqual(decoded, old)
  }
  func testInvalidAndOverlappingCadenceSamplesAreNotReportedAsRecordedCadence() {
    var value = makeWorkout()
    value.dynamics["HKQuantityTypeIdentifierStepCount"] = [
      TimedValue(start: start, end: start.addingTimeInterval(90), value: 250),
      TimedValue(start: start.addingTimeInterval(60), end: value.end, value: 170)
    ]
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(value))
    value.averagePowerWatts = .infinity
    value.averageCadenceStepsPerMinute = -1
    value.dynamics = [:]
    XCTAssertNil(WorkoutSummaryMetrics.averagePower(value))
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(value))
  }

  func testCadenceCollapsesExactDuplicatesWithoutCountingConflictingIntervals() {
    let end = start.addingTimeInterval(120)
    let first = TimedValue(start: start, end: start.addingTimeInterval(60), value: 168)
    let second = TimedValue(start: first.end, end: end, value: 174)
    let duplicate = WorkoutSummaryMetrics.normalizedStepSamples([second, first, first],
      from: start, to: end, pauses: [])
    XCTAssertEqual(duplicate, [first, second])
    XCTAssertEqual(WorkoutSummaryMetrics.cadence(from: [second, first, first],
      start: start, end: end, pauses: []), 171)

    let conflicting = TimedValue(start: first.start, end: first.end, value: 200)
    let accepted = WorkoutSummaryMetrics.normalizedStepSamples([second, first, conflicting],
      from: start, to: end, pauses: [])
    XCTAssertEqual(accepted, [second])
    XCTAssertNil(WorkoutSummaryMetrics.cadence(from: [second, first, conflicting],
      start: start, end: end, pauses: []))
  }

  func testCadenceClipsWorkoutBoundsAndRemovesPausedStepsAndTime() throws {
    let end = start.addingTimeInterval(120)
    let steps = TimedValue(start: start.addingTimeInterval(-20),
      end: end.addingTimeInterval(10), value: 450)
    let pause = Pause(start: start.addingTimeInterval(40), end: start.addingTimeInterval(70))
    let result = WorkoutSummaryMetrics.normalizedStepSamples([steps],
      from: start, to: end, pauses: [pause])
    XCTAssertEqual(result.map(\.start), [start, pause.end])
    XCTAssertEqual(result.map(\.end), [pause.start, end])
    XCTAssertEqual(result.reduce(0) { $0 + $1.value }, 270, accuracy: 0.0001)
    let rate = try XCTUnwrap(WorkoutSummaryMetrics.cadence(from: result,
      start: start, end: end, pauses: [pause]))
    XCTAssertEqual(rate, 180, accuracy: 0.0001)
  }

  func testCadenceRequiresActiveCoverageForBothWorkoutAndSplit() throws {
    let end = start.addingTimeInterval(120)
    let reliable = TimedValue(start: start, end: start.addingTimeInterval(108), value: 324)
    let sparse = TimedValue(start: start, end: start.addingTimeInterval(107), value: 321)
    var workout = makeWorkout()
    workout.dynamics["HKQuantityTypeIdentifierStepCount"] = [reliable]
    XCTAssertEqual(try XCTUnwrap(WorkoutSummaryMetrics.averageCadence(workout)), 180, accuracy: 0.0001)
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(workout, from: start.addingTimeInterval(60), to: end))
    workout.dynamics["HKQuantityTypeIdentifierStepCount"] = [sparse]
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(workout))
    workout.averageCadenceStepsPerMinute = 0
    XCTAssertNil(WorkoutSummaryMetrics.averageCadence(workout))
  }

}
