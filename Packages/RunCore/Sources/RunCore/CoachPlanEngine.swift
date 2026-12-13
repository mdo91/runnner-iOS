import CryptoKit
import Foundation

public enum CoachPlanEngine {
  private static let templateVersion = 1
  private static let minimumSessionMinutes = 10

  /// Four rolling seven-day buckets keep the result independent of calendar week preferences.
  public static func suggestBaseline(
    from runs: [RunData], now: Date, calendar: Calendar
  ) -> CoachBaseline? {
    let today = calendar.startOfDay(for: now)
    guard let firstDay = calendar.date(byAdding: .day, value: -27, to: today) else { return nil }
    var counts = Array(repeating: 0, count: 4)
    var durations = Array(repeating: 0.0, count: 4)
    var longest = 0.0
    var acceptedInStartWindow: [RunData] = []
    var seen = Set<UUID>()
    for run in runs.sorted(by: {
      if $0.start != $1.start { return $0.start > $1.start }
      if $0.end != $1.end { return $0.end < $1.end }
      return $0.id.uuidString < $1.id.uuidString
    }) {
      guard run.start >= firstDay, run.end <= now, run.duration.isFinite,
        seen.insert(run.id).inserted
      else { continue }
      let seconds = min(run.end.timeIntervalSince(run.start), run.duration)
      guard (60...21_600).contains(seconds) else { continue }
      // The same session may arrive from the watch and a second Health writer.
      // A different workout can fall between copies in start-date order.
      acceptedInStartWindow.removeAll { $0.start.timeIntervalSince(run.start) > 60 }
      if acceptedInStartWindow.contains(where: { prior in
        abs(run.end.timeIntervalSince(prior.end)) <= 60
          && abs(run.duration - prior.duration) <= 60
      }) { continue }
      let day = calendar.startOfDay(for: run.start)
      guard let daysAgo = calendar.dateComponents([.day], from: day, to: today).day,
        (0...27).contains(daysAgo)
      else { continue }
      acceptedInStartWindow.append(run)
      counts[daysAgo / 7] += 1
      durations[daysAgo / 7] += seconds
      longest = max(longest, seconds)
    }
    guard counts.filter({ $0 > 0 }).count >= 3, counts[0] + counts[1] > 0 else { return nil }
    let typicalCounts = counts.sorted()
    let typicalDurations = durations.sorted()
    let weeklyMinutes = Int((typicalDurations[1] + typicalDurations[2]) / 120)
    return CoachBaseline(
      runsPerWeek: (typicalCounts[1] + typicalCounts[2]) / 2,
      weeklyMinutes: weeklyMinutes,
      longestRunMinutes: Int(longest / 60))
  }

  public static func generate(_ request: CoachPlanRequest) throws -> CoachPlan {
    guard let preset = request.distance.preset else { throw CoachPlanError.unsupportedDistance }
    guard let timeZone = TimeZone(identifier: request.timeZoneIdentifier) else {
      throw CoachPlanError.invalidTimeZone
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let weeklyCapacity = try validate(request, preset: preset)
    let dates = try blockDates(for: request, weeks: preset.weeks, calendar: calendar)
    let availability = Dictionary(uniqueKeysWithValues: request.availability.map {
      ($0.weekday, $0.maximumMinutes)
    })
    let peakWeeklyMinutes = min(weeklyCapacity, preset.maximumWeeklyMinutes)
    var buildMinutes = min(request.baseline.weeklyMinutes, peakWeeklyMinutes)
    var buildLongMinutes = min(request.baseline.longestRunMinutes, preset.maximumLongRunMinutes)
    var sessions: [CoachSession] = []

    for week in 0..<preset.weeks {
      let phase = phase(for: week, preset: preset)
      if phase == .build && week > 0 {
        buildMinutes = min(peakWeeklyMinutes, buildMinutes * 104 / 100)
        buildLongMinutes = min(preset.maximumLongRunMinutes, buildLongMinutes * 108 / 100)
      }
      let percentage = trainingPercentage(phase: phase, week: week, preset: preset)
      let slots = (0..<7).compactMap { day -> Slot? in
        let offset = week * 7 + day
        guard let date = calendar.date(byAdding: .day, value: offset, to: dates.start),
          date < dates.goal,
          let nextDay = calendar.date(byAdding: .day, value: 1, to: date),
          nextDay < dates.goal
        else { return nil }
        let weekday = calendar.component(.weekday, from: date)
        return availability[weekday].map {
          Slot(date: date, offset: offset, weekday: weekday, capacity: $0)
        }
      }
      sessions += trainingWeek(
        slots: slots, week: week + 1, phase: phase, weeklyMinutes: buildMinutes * percentage / 100,
        longMinutes: buildLongMinutes * percentage / 100,
        longWeekday: request.longRunWeekday, planID: request.planID)
    }

    guard let goalOffset = calendar.dateComponents([.day], from: dates.start, to: dates.goal).day else {
      throw CoachPlanError.invalidDates
    }
    sessions.append(CoachSession(
      id: sessionID(request.planID, offset: goalOffset), week: preset.weeks, phase: .taper,
      date: dates.goal, kind: .race,
      steps: [CoachWorkoutStep(kind: .run, distanceMeters: request.distance.meters, effort: .steady)]))
    return CoachPlan(
      request: request, templateVersion: templateVersion, startDate: dates.start, goalDate: dates.goal,
      revision: 0, sessions: sessions)
  }

  private static func validate(_ request: CoachPlanRequest, preset: CoachPlanPreset) throws -> Int {
    let baseline = request.baseline
    guard (1...14).contains(baseline.runsPerWeek),
      (1...2_520).contains(baseline.weeklyMinutes),
      (1...360).contains(baseline.longestRunMinutes),
      baseline.longestRunMinutes <= baseline.weeklyMinutes
    else { throw CoachPlanError.invalidBaseline }
    let minimum = preset.minimum
    guard baseline.runsPerWeek >= minimum.runsPerWeek,
      baseline.weeklyMinutes >= minimum.weeklyMinutes,
      baseline.longestRunMinutes >= minimum.longestRunMinutes
    else { throw CoachPlanError.insufficientBaseline(required: minimum) }

    let availability = request.availability
    guard availability.count >= minimum.runsPerWeek, availability.count <= 7,
      Set(availability.map(\.weekday)).count == availability.count,
      availability.allSatisfy({
        (1...7).contains($0.weekday) && (minimumSessionMinutes...360).contains($0.maximumMinutes)
      }),
      let longDay = availability.first(where: { $0.weekday == request.longRunWeekday }),
      longDay.maximumMinutes >= minimum.longestRunMinutes
    else { throw CoachPlanError.invalidAvailability }
    let capacity = availability.reduce(0) { $0 + $1.maximumMinutes }
    guard capacity >= minimum.weeklyMinutes else { throw CoachPlanError.invalidAvailability }
    return capacity
  }

  private static func blockDates(
    for request: CoachPlanRequest, weeks: Int, calendar: Calendar
  ) throws -> (start: Date, goal: Date) {
    func isValid(_ date: Date) -> Bool {
      abs(date.timeIntervalSinceReferenceDate) < 10_000_000_000
    }
    guard isValid(request.startDate), request.raceDate.map(isValid) ?? true else {
      throw CoachPlanError.invalidDates
    }
    let requestedStart = calendar.startOfDay(for: request.startDate)
    let blockDays = weeks * 7 - 1
    guard let earliest = calendar.date(byAdding: .day, value: blockDays, to: requestedStart) else {
      throw CoachPlanError.invalidDates
    }
    if let race = request.raceDate {
      let goal = calendar.startOfDay(for: race)
      guard goal >= earliest else { throw CoachPlanError.raceDateTooSoon(earliest: earliest) }
      guard let start = calendar.date(byAdding: .day, value: -blockDays, to: goal) else {
        throw CoachPlanError.invalidDates
      }
      return (start, goal)
    }
    let finalWeekday = calendar.component(.weekday, from: earliest)
    let availableWeekdays = request.availability.map(\.weekday)
    let daysBack = availableWeekdays.map { (finalWeekday - $0 + 7) % 7 }.min()
    guard let daysBack, let goal = calendar.date(byAdding: .day, value: -daysBack, to: earliest) else {
      throw CoachPlanError.invalidDates
    }
    return (requestedStart, goal)
  }

  private static func phase(for week: Int, preset: CoachPlanPreset) -> CoachWeekPhase {
    if week >= preset.weeks - preset.taperWeeks { return .taper }
    if (week + 1).isMultiple(of: 4) { return .recovery }
    return .build
  }

  private static func trainingPercentage(
    phase: CoachWeekPhase, week: Int, preset: CoachPlanPreset
  ) -> Int {
    switch phase {
    case .build: 100
    case .recovery: 85
    case .taper:
      switch preset.weeks - week {
      case 3: 85
      case 2: 75
      default: 55
      }
    }
  }

  private struct Slot {
    let date: Date
    let offset: Int
    let weekday: Int
    let capacity: Int
  }

  private static func trainingWeek(
    slots: [Slot], week: Int, phase: CoachWeekPhase, weeklyMinutes: Int, longMinutes: Int,
    longWeekday: Int, planID: UUID
  ) -> [CoachSession] {
    var sessions: [CoachSession] = []
    var remaining = weeklyMinutes
    let longSlot = slots.first { $0.weekday == longWeekday }
    let longSessionMinutes = longSlot.map {
      min($0.capacity, longMinutes, weeklyMinutes * 45 / 100)
    } ?? 0
    if let longSlot, longSessionMinutes >= minimumSessionMinutes {
      sessions.append(session(longSlot, kind: .longRun, minutes: longSessionMinutes))
      remaining -= longSessionMinutes
    }
    let ordinary = slots.filter { $0.weekday != longSlot?.weekday }.sorted {
      $0.capacity == $1.capacity ? $0.offset < $1.offset : $0.capacity < $1.capacity
    }
    let ordinaryLimit = longSessionMinutes >= minimumSessionMinutes ? longSessionMinutes : longMinutes
    for (index, slot) in ordinary.enumerated() {
      let slotsLeft = ordinary.count - index
      let minutes = min(slot.capacity, ordinaryLimit, (remaining + slotsLeft - 1) / slotsLeft)
      guard minutes >= minimumSessionMinutes else { continue }
      sessions.append(session(slot, kind: .easy, minutes: minutes))
      remaining -= minutes
    }
    sessions.sort { $0.date < $1.date }
    if phase == .build, week > 2 {
      for index in sessions.indices {
        let candidate = sessions[index]
        guard candidate.kind == .easy, let minutes = candidate.plannedMinutes, minutes >= 24,
          let slot = slots.first(where: { $0.date == candidate.date }),
          (2...5).contains(abs(slot.weekday - longWeekday))
        else { continue }
        sessions[index] = session(slot, kind: .quality, minutes: minutes)
        break
      }
    }
    return sessions

    func session(_ slot: Slot, kind: CoachSessionKind, minutes: Int) -> CoachSession {
      CoachSession(
        id: sessionID(planID, offset: slot.offset), week: week, phase: phase, date: slot.date,
        kind: kind, steps: workoutSteps(kind: kind, minutes: minutes))
    }
  }

  private static func workoutSteps(kind: CoachSessionKind, minutes: Int) -> [CoachWorkoutStep] {
    guard kind == .quality else {
      return [CoachWorkoutStep(kind: .run, minutes: minutes, effort: .easy)]
    }
    let work = minutes - 17
    return [
      CoachWorkoutStep(kind: .warmUp, minutes: 8, effort: .easy),
      CoachWorkoutStep(kind: .run, minutes: work / 2, effort: .steady),
      CoachWorkoutStep(kind: .recovery, minutes: 4, effort: .easy),
      CoachWorkoutStep(kind: .run, minutes: work - work / 2, effort: .steady),
      CoachWorkoutStep(kind: .coolDown, minutes: 5, effort: .easy),
    ]
  }

  private static func sessionID(_ plan: UUID, offset: Int) -> UUID {
    var bytes = Array(SHA256.hash(data: Data("\(plan.uuidString):\(offset)".utf8)).prefix(16))
    bytes[6] = (bytes[6] & 0x0f) | 0x80
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    return UUID(uuid: (
      bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
      bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
  }
}
