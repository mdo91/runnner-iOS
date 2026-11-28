import Foundation
import XCTest
@testable import RunCore

final class RecordedHeartRateZonesTests: XCTestCase {
  private func summary(count: Int = 5, source: RecordedHeartRateZones.Source = .system) -> RecordedHeartRateZones {
    let boundaries = (1..<count).map { 90 + Double($0) * 15 }
    return RecordedHeartRateZones(source: source, zones: (0..<count).map { offset in
      RecordedHeartRateZone(index: offset + 1,
        lowerBoundBpm: offset == 0 ? nil : boundaries[offset - 1],
        upperBoundBpm: offset == count - 1 ? nil : boundaries[offset],
        seconds: Double(offset) * 15)
    })
  }

  func testRecordedBoundsDurationsAndSourceRoundTripWithoutRunnerPreferences() throws {
    for source in RecordedHeartRateZones.Source.allCases {
      let recorded = summary(source: source)
      XCTAssertTrue(recorded.isValid)
      let decoded = try JSONDecoder().decode(RecordedHeartRateZones.self,
        from: JSONEncoder().encode(recorded))
      XCTAssertEqual(decoded, recorded)
      XCTAssertNil(decoded.zones.first?.lowerBoundBpm)
      XCTAssertNil(decoded.zones.last?.upperBoundBpm)
      XCTAssertEqual(decoded.zones.map(\.index), [1, 2, 3, 4, 5])
      XCTAssertEqual(decoded.zones.map(\.seconds), [0, 15, 30, 45, 60])
    }
  }

  func testSupportsAppleCustomZoneCountsInsteadOfAssumingFive() {
    XCTAssertTrue(summary(count: 3, source: .app).isValid)
    XCTAssertTrue(summary(count: 9, source: .app).isValid)
    XCTAssertFalse(summary(count: 2).isValid)
    XCTAssertFalse(summary(count: 10).isValid)
  }

  func testRejectsDuplicateOrMissingIndicesAndNoncontiguousOrUnboundedInteriorRanges() {
    var changed = summary()
    changed.zones[1].index = 1
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[1].index = 3
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[2].lowerBoundBpm! += 1
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[2].lowerBoundBpm = nil
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[2].upperBoundBpm = nil
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[2].upperBoundBpm = changed.zones[2].lowerBoundBpm
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[0].lowerBoundBpm = 50
    XCTAssertFalse(changed.isValid)
    changed = summary()
    changed.zones[4].upperBoundBpm = 250
    XCTAssertFalse(changed.isValid)
  }

  func testRejectsInvalidMeasurementsBeforeTheyReachDisplayOrChat() {
    for invalid in [-1.0, Double.nan, .infinity, 604_801] {
      var changed = summary()
      changed.zones[2].seconds = invalid
      XCTAssertFalse(changed.isValid)
    }
    for invalid in [-1.0, Double.nan, .infinity, 301] {
      var changed = summary()
      changed.zones[0].upperBoundBpm = invalid
      XCTAssertFalse(changed.isValid)
    }
  }

  func testUnavailableOrInvalidRefreshPreservesEarlierRecordedZones() {
    let previous = summary(source: .user)
    XCTAssertEqual(RecordedHeartRateZones.merging(nil, preserving: previous), previous)
    var invalid = summary()
    invalid.zones[2].seconds = -1
    XCTAssertEqual(RecordedHeartRateZones.merging(invalid, preserving: previous), previous)
    XCTAssertNil(RecordedHeartRateZones.merging(nil, preserving: invalid))
    let refreshed = summary(source: .app)
    XCTAssertEqual(RecordedHeartRateZones.merging(refreshed, preserving: previous), refreshed)
  }

  func testExistingWorkoutPayloadDecodesAndEnrichmentRetainsItsIdentityAndImportDate() throws {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let imported = Date(timeIntervalSince1970: 1_700_100_000)
    var original = RunData(start: start, end: start.addingTimeInterval(900), duration: 900,
      distanceMeters: 3000, source: "Watch", importedAt: imported)
    var oldObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    oldObject.removeValue(forKey: "recordedHeartRateZones")
    let legacy = try JSONDecoder().decode(RunData.self,
      from: JSONSerialization.data(withJSONObject: oldObject))
    XCTAssertEqual(legacy.id, original.id)
    XCTAssertEqual(legacy.importedAt, imported)
    XCTAssertNil(legacy.recordedHeartRateZones)
    original.recordedHeartRateZones = summary()
    let stored = try JSONDecoder().decode(RunData.self, from: JSONEncoder().encode(original))
    XCTAssertEqual(stored, original)
    XCTAssertEqual(stored.id, legacy.id)
    XCTAssertEqual(stored.importedAt, legacy.importedAt)
    XCTAssertNotNil(stored.recordedHeartRateZones)
  }
}
