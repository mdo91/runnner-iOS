import Foundation

/// One recorded HealthKit workout zone. Indices are one-based for display and sharing.
/// The first lower bound and last upper bound can be absent; these are unbounded ranges.
public struct RecordedHeartRateZone: Codable, Sendable, Equatable, Identifiable {
  public var index: Int
  public var lowerBoundBpm: Double?
  public var upperBoundBpm: Double?
  public var seconds: Double
  public var id: Int { index }

  public init(index: Int, lowerBoundBpm: Double?, upperBoundBpm: Double?, seconds: Double) {
    self.index = index
    self.lowerBoundBpm = lowerBoundBpm
    self.upperBoundBpm = upperBoundBpm
    self.seconds = seconds
  }
}

/// The boundaries and durations saved with a workout, rather than today's zone preferences.
public struct RecordedHeartRateZones: Codable, Sendable, Equatable {
  public enum Source: String, Codable, Sendable, CaseIterable {
    case system, user, app
  }
  public var source: Source
  public var zones: [RecordedHeartRateZone]

  public init(source: Source, zones: [RecordedHeartRateZone]) {
    self.source = source
    self.zones = zones
  }

  public var isValid: Bool {
    guard (3...9).contains(zones.count), zones.first?.lowerBoundBpm == nil,
      zones.last?.upperBoundBpm == nil else { return false }
    for (offset, zone) in zones.enumerated() {
      guard zone.index == offset + 1, zone.seconds.isFinite,
        (0...604_800).contains(zone.seconds) else { return false }
      if let lower = zone.lowerBoundBpm {
        guard lower.isFinite, (0...300).contains(lower) else { return false }
      } else if offset != 0 { return false }
      if let upper = zone.upperBoundBpm {
        guard upper.isFinite, (0...300).contains(upper) else { return false }
      } else if offset != zones.count - 1 { return false }
      if let lower = zone.lowerBoundBpm, let upper = zone.upperBoundBpm,
        upper <= lower { return false }
      if offset > 0 {
        guard let previousUpper = zones[offset - 1].upperBoundBpm,
          let lower = zone.lowerBoundBpm, previousUpper == lower else { return false }
      }
    }
    return zones.reduce(0) { $0 + $1.seconds }.isFinite
  }

  /// HealthKit intentionally returns no data for some unauthorized or unavailable reads.
  /// Such a refresh must not erase a valid summary imported on an earlier occasion.
  public static func merging(_ incoming: Self?, preserving existing: Self?) -> Self? {
    if let incoming, incoming.isValid { return incoming }
    if let existing, existing.isValid { return existing }
    return nil
  }
}
