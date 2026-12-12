import Foundation
import RunCore

struct CoachSetupValues {
  var distance = CoachRaceDistance.fiveK
  var raceDate: Date?
  var minutesByWeekday: [Int: Int] = [1: 75, 3: 35, 5: 35]
  var longDay = 1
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
    let today = calendar.startOfDay(for: now)
    let future = state.plan.sessions.filter {
      $0.date >= today && $0.kind != .race && !state.skipped.contains($0.id)
        && state.reviews?.sessions[$0.id] == nil
    }.sorted { $0.date < $1.date }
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
    case .rest, .skip: return .skip(target.id)
    }
  }
}
