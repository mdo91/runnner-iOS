import Foundation

public enum CoachRaceDistance: String, Codable, CaseIterable, Sendable {
  case fiveK, tenK, halfMarathon, marathon

  public var meters: Int {
    switch self {
    case .fiveK: 5_000
    case .tenK: 10_000
    case .halfMarathon: 21_098
    case .marathon: 42_195
    }
  }

  public var preset: CoachPlanPreset? {
    switch self {
    case .fiveK:
      CoachPlanPreset(
        weeks: 8, taperWeeks: 1,
        minimum: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 60, longestRunMinutes: 25),
        maximumWeeklyMinutes: 180, maximumLongRunMinutes: 60)
    case .tenK:
      CoachPlanPreset(
        weeks: 10, taperWeeks: 1,
        minimum: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 90, longestRunMinutes: 40),
        maximumWeeklyMinutes: 230, maximumLongRunMinutes: 85)
    case .halfMarathon:
      CoachPlanPreset(
        weeks: 12, taperWeeks: 2,
        minimum: CoachBaseline(runsPerWeek: 3, weeklyMinutes: 150, longestRunMinutes: 65),
        maximumWeeklyMinutes: 320, maximumLongRunMinutes: 125)
    case .marathon:
      CoachPlanPreset(
        weeks: 18, taperWeeks: 3,
        minimum: CoachBaseline(runsPerWeek: 4, weeklyMinutes: 210, longestRunMinutes: 105),
        maximumWeeklyMinutes: 450, maximumLongRunMinutes: 180)
    }
  }
}

public struct CoachPlanPreset: Codable, Equatable, Sendable {
  public let weeks: Int
  public let taperWeeks: Int
  public let minimum: CoachBaseline
  public let maximumWeeklyMinutes: Int
  public let maximumLongRunMinutes: Int
}

public struct CoachBaseline: Codable, Equatable, Sendable {
  public let runsPerWeek: Int
  public let weeklyMinutes: Int
  public let longestRunMinutes: Int

  public init(runsPerWeek: Int, weeklyMinutes: Int, longestRunMinutes: Int) {
    self.runsPerWeek = runsPerWeek
    self.weeklyMinutes = weeklyMinutes
    self.longestRunMinutes = longestRunMinutes
  }
}

public struct CoachAvailability: Codable, Equatable, Sendable {
  /// Foundation's Gregorian weekday, where Sunday is 1 and Saturday is 7.
  public let weekday: Int
  public let maximumMinutes: Int

  public init(weekday: Int, maximumMinutes: Int) {
    self.weekday = weekday
    self.maximumMinutes = maximumMinutes
  }
}

public struct CoachPlanRequest: Codable, Equatable, Sendable {
  public let planID: UUID
  public let distance: CoachRaceDistance
  public let startDate: Date
  public let raceDate: Date?
  public let timeZoneIdentifier: String
  public let availability: [CoachAvailability]
  public let longRunWeekday: Int
  public let baseline: CoachBaseline

  public init(
    planID: UUID, distance: CoachRaceDistance, startDate: Date, raceDate: Date?,
    timeZoneIdentifier: String, availability: [CoachAvailability], longRunWeekday: Int,
    baseline: CoachBaseline
  ) {
    self.planID = planID
    self.distance = distance
    self.startDate = startDate
    self.raceDate = raceDate
    self.timeZoneIdentifier = timeZoneIdentifier
    self.availability = availability
    self.longRunWeekday = longRunWeekday
    self.baseline = baseline
  }
}

public enum CoachPlanError: Error, Equatable, Sendable {
  case unsupportedDistance
  case invalidTimeZone
  case invalidDates
  case invalidAvailability
  case invalidBaseline
  case insufficientBaseline(required: CoachBaseline)
  case raceDateTooSoon(earliest: Date)
}

public enum CoachSessionKind: String, Codable, CaseIterable, Sendable {
  case easy, quality, longRun, race
}

public enum CoachWeekPhase: String, Codable, Equatable, Sendable {
  case build, recovery, taper
}

public enum CoachStepKind: String, Codable, Sendable {
  case warmUp, run, recovery, coolDown
}

public enum CoachEffort: String, Codable, Sendable {
  case easy, steady, hard
}

public struct CoachWorkoutStep: Codable, Equatable, Sendable {
  public let kind: CoachStepKind
  public let minutes: Int?
  public let distanceMeters: Int?
  public let effort: CoachEffort

  public init(
    kind: CoachStepKind, minutes: Int? = nil, distanceMeters: Int? = nil, effort: CoachEffort
  ) {
    self.kind = kind
    self.minutes = minutes
    self.distanceMeters = distanceMeters
    self.effort = effort
  }
}

public struct CoachSession: Codable, Equatable, Identifiable, Sendable {
  public let id: UUID
  public let week: Int
  public let phase: CoachWeekPhase
  public var date: Date
  public var kind: CoachSessionKind
  public var steps: [CoachWorkoutStep]

  public var plannedMinutes: Int? {
    guard !steps.isEmpty, steps.allSatisfy({ $0.minutes != nil }) else { return nil }
    return steps.compactMap(\.minutes).reduce(0, +)
  }

  public var plannedDistanceMeters: Int? {
    guard !steps.isEmpty, steps.allSatisfy({ $0.distanceMeters != nil }) else { return nil }
    return steps.compactMap(\.distanceMeters).reduce(0, +)
  }
}

public struct CoachPlan: Codable, Equatable, Identifiable, Sendable {
  public let request: CoachPlanRequest
  public let templateVersion: Int
  public let startDate: Date
  public let goalDate: Date
  public var revision: Int
  public var sessions: [CoachSession]

  public var id: UUID { request.planID }
}
