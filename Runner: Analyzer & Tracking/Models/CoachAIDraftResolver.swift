import Foundation
import RunCore

struct CoachSetupValues {
  var distance = CoachRaceDistance.fiveK
  var raceDate: Date?
  private var customAvailability: [Int: Int]?
  var longDay: Int {
    didSet {
      // Choosing a different long day also commits the runner's current schedule.
      if customAvailability == nil && oldValue != longDay { customAvailability = minutesByWeekday }
    }
  }

  init(distance: CoachRaceDistance = .fiveK, raceDate: Date? = nil,
       minutesByWeekday: [Int: Int]? = nil, longDay: Int = 1) {
    self.distance = distance
    self.raceDate = raceDate
    self.customAvailability = minutesByWeekday
    self.longDay = longDay
  }

  // These are time slots, not an assumed training history. Keep all edits
  // and any explicitly supplied availability when the race goal changes.
  var minutesByWeekday: [Int: Int] {
    get {
      if let customAvailability { return customAvailability }
      switch distance {
      case .fiveK, .tenK: return [1: 75, 3: 35, 5: 35]
      case .halfMarathon: return [1: 100, 3: 45, 5: 45]
      case .marathon: return [1: 150, 3: 45, 5: 45, 7: 40]
      }
    }
    set { customAvailability = newValue }
  }
}

enum CoachAIDraftResolver {
  static func setup(_ input: CoachAIIntent.Setup, calendar: Calendar) throws -> CoachSetupValues? {
    // A missing distance is an unanswered question. The default form value is not an AI choice.
    guard let goal = input.goal else { return nil }
    let date = input.raceDate.flatMap { CoachAISelector.parseDate($0, calendar: calendar) }
    if input.raceDate != nil && date == nil { throw CoachAIError.invalidDraft }
    let days = (input.availableWeekdays ?? []).map { $0 % 7 + 1 }
    let providedLongDay = input.longRunWeekday.map { $0 % 7 + 1 }
    let longDay = providedLongDay.flatMap { days.contains($0) ? $0 : nil } ?? days.first ?? 1
    if let minutes = input.minutesPerRun, !(10...240).contains(minutes) { throw CoachAIError.invalidDraft }
    let availability = Dictionary(uniqueKeysWithValues: days.map { ($0, input.minutesPerRun ?? 40) })
    return CoachSetupValues(distance: goal.distance, raceDate: date, minutesByWeekday: availability, longDay: longDay)
  }

  static func edit(
    _ input: CoachAIIntent.Edit, state: CoachPlanState, expected: CoachAIPlanRevision, now: Date
  ) throws -> CoachPlanEdit {
    guard expected == CoachAIPlanRevision(state.plan) else { throw CoachAIError.stale }
    let calendar = coachCalendar(for: state.plan)
    let future = state.upcomingSessions(from: now).filter { $0.kind != .race }
    let targetDate = input.target.relative == .next
      ? future.first?.date
      : input.target.day(from: now, calendar: calendar)
    let matches = future.filter { $0.date == targetDate }
    guard matches.count == 1, let target = matches.first else { throw CoachAIError.invalidDraft }
    switch input.action {
    case .move:
      guard let date = input.moveTo?.day(from: now, calendar: calendar) else { throw CoachAIError.invalidDraft }
      return .move(target.id, date)
    case .shorten:
      guard let minutes = input.durationMinutes else { throw CoachAIError.invalidDraft }
      return .shorten(target.id, minutes)
    case .easy: return .easy(target.id)
    case .rest: return .rest(target.id)
    case .skip: return .skip(target.id)
    }
  }
}
