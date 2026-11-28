import HealthKit
import RunCore

/// Reads the configuration and durations attached to a completed workout.
/// Current Health settings are deliberately not used to reinterpret historical zones.
enum RecordedWorkoutZones {
  static func read(_ workout: HKWorkout) -> RecordedHeartRateZones? {
    guard #available(iOS 27.0, *) else { return nil }
    let type = HKQuantityType(.heartRate)
    guard let group = workout.zoneGroupsByType?[type] else { return nil }
    return summary(configuration: group.configuration,
      durations: group.zoneDurations.map { (zoneIndex: $0.zone.index, seconds: $0.duration) })
  }

  /// Also keeps conversion testable with public HealthKit configurations, without reading or writing Health data.
  @available(iOS 27.0, *)
  static func summary(configuration: HKWorkoutZoneConfiguration,
    durations: [(zoneIndex: Int, seconds: Double)]) -> RecordedHeartRateZones? {
    guard configuration.quantityType == HKQuantityType(.heartRate),
      durations.count == configuration.zones.count,
      Set(durations.map(\.zoneIndex)).count == durations.count,
      Set(durations.map(\.zoneIndex)) == Set(configuration.zones.map(\.index)) else { return nil }
    let times = Dictionary(uniqueKeysWithValues: durations.map { ($0.zoneIndex, $0.seconds) })
    let source: RecordedHeartRateZones.Source
    switch configuration.source {
    case .system: source = .system
    case .user: source = .user
    case .app: source = .app
    @unknown default: return nil
    }
    let unit = HKUnit.count().unitDivided(by: .minute())
    let zones = configuration.zones.sorted { $0.index < $1.index }.compactMap { zone -> RecordedHeartRateZone? in
      guard let seconds = times[zone.index] else { return nil }
      return RecordedHeartRateZone(index: zone.index + 1,
        lowerBoundBpm: zone.minimum?.doubleValue(for: unit),
        upperBoundBpm: zone.maximum?.doubleValue(for: unit), seconds: seconds)
    }
    let result = RecordedHeartRateZones(source: source, zones: zones)
    return result.isValid ? result : nil
  }
}
