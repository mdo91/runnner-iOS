import HealthKit
import RunCore
import XCTest

final class RecordedWorkoutZonesTests: XCTestCase {
  func testAppleConfigurationConvertsIndicesBoundsSourceAndRecordedDurations() throws {
    guard #available(iOS 27.0, *) else { throw XCTSkip("Recorded workout zone API requires iOS 27") }
    let bpm = HKUnit.count().unitDivided(by: .minute())
    let configuration = try HKWorkoutZoneConfiguration(quantityType: HKQuantityType(.heartRate),
      zoneBoundaries: [110.5, 130, 150, 170].map { HKQuantity(unit: bpm, doubleValue: $0) })
    let result = try XCTUnwrap(RecordedWorkoutZones.summary(configuration: configuration,
      durations: [(4, 5), (2, 900), (0, 0), (3, 150), (1, 45)]))
    XCTAssertEqual(result.source, .app)
    XCTAssertEqual(result.zones.map(\.index), [1, 2, 3, 4, 5])
    XCTAssertNil(result.zones[0].lowerBoundBpm)
    XCTAssertNil(result.zones[4].upperBoundBpm)
    XCTAssertEqual(result.zones[0].upperBoundBpm, 110.5)
    XCTAssertEqual(result.zones[1].lowerBoundBpm, 110.5)
    XCTAssertEqual(result.zones[2].lowerBoundBpm, 130)
    XCTAssertEqual(result.zones.map(\.seconds), [0, 45, 900, 150, 5])
  }

  func testIncompleteOrDuplicateDurationDataDoesNotInventMissingZeroMeasurements() throws {
    guard #available(iOS 27.0, *) else { throw XCTSkip("Recorded workout zone API requires iOS 27") }
    let bpm = HKUnit.count().unitDivided(by: .minute())
    let configuration = try HKWorkoutZoneConfiguration(quantityType: HKQuantityType(.heartRate),
      zoneBoundaries: [120, 150].map { HKQuantity(unit: bpm, doubleValue: $0) })
    XCTAssertNil(RecordedWorkoutZones.summary(configuration: configuration, durations: [(0, 20), (1, 30)]))
    XCTAssertNil(RecordedWorkoutZones.summary(configuration: configuration, durations: [(0, 20), (1, 30), (1, 40)]))
    XCTAssertNil(RecordedWorkoutZones.summary(configuration: configuration, durations: [(0, 20), (1, 30), (3, 40)]))
    XCTAssertNil(RecordedWorkoutZones.summary(configuration: configuration, durations: [(0, 20), (1, -1), (2, 40)]))
  }

  func testCyclingPowerConfigurationCannotBeImportedAsHeartRateZones() throws {
    guard #available(iOS 27.0, *) else { throw XCTSkip("Recorded workout zone API requires iOS 27") }
    let configuration = try HKWorkoutZoneConfiguration(quantityType: HKQuantityType(.cyclingPower),
      zoneBoundaries: [120, 200].map { HKQuantity(unit: .watt(), doubleValue: $0) })
    XCTAssertNil(RecordedWorkoutZones.summary(configuration: configuration,
      durations: [(0, 30), (1, 60), (2, 10)]))
  }
}
