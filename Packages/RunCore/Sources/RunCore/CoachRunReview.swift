import Foundation

public struct CoachRunLink: Codable, Equatable, Sendable {
  public let runID: UUID
  public var effort: Int?

  public init(runID: UUID, effort: Int? = nil) {
    self.runID = runID
    self.effort = effort
  }
}

public struct CoachRunLinks: Codable, Equatable, Sendable {
  public var sessions: [UUID: CoachRunLink] = [:]
  public var excludedFromAutoLink: Set<UUID> = []

  public init() {}

  public mutating func unlink(sessionID: UUID) {
    sessions.removeValue(forKey: sessionID)
    excludedFromAutoLink.insert(sessionID)
  }

  public mutating func recordEffort(_ effort: Int?, sessionID: UUID) {
    guard effort.map({ (1...10).contains($0) }) ?? true else { return }
    sessions[sessionID]?.effort = effort
  }
}

public struct CoachSessionReview: Equatable, Sendable {
  public let runID: UUID
  public let workoutDate: Date
  public let plannedMinutes: Int?
  public let plannedDistanceMeters: Int?
  public let actualMovingMinutes: Double?
  public let actualDistanceMeters: Double?
  public let averagePaceSecondsPerKm: Double?
  public let checkedInEffort: Int?
  public let recordedEffort: Double?

  public init?(session: CoachSession, link: CoachRunLink, snapshot: RunAnalyticsSnapshot) {
    guard let run = snapshot.runs.first(where: { $0.id == link.runID }) else { return nil }
    let metrics = snapshot.metrics[run.id] ?? RunCalculator.metrics(run)
    runID = run.id
    workoutDate = run.start
    plannedMinutes = session.plannedMinutes
    plannedDistanceMeters = session.plannedDistanceMeters
    actualMovingMinutes = metrics.movingSeconds.isFinite && metrics.movingSeconds > 0
      ? metrics.movingSeconds / 60 : nil
    actualDistanceMeters = metrics.distanceMeters
    averagePaceSecondsPerKm = metrics.averagePaceSecondsPerKm
    checkedInEffort = link.effort
    recordedEffort = run.perceivedEffort.flatMap { (1...10).contains($0) ? $0 : nil }
  }
}

public enum CoachRunMatcher {
  public static func reconcile(
    plan: CoachPlan, skipped: Set<UUID>, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot,
    deletedRunIDs: Set<UUID>, now: Date
  ) -> CoachRunLinks {
    var result = state
    for (sessionID, link) in state.sessions where deletedRunIDs.contains(link.runID) {
      result.unlink(sessionID: sessionID)
    }
    guard let timeZone = TimeZone(identifier: plan.request.timeZoneIdentifier) else { return result }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let sessions = plan.sessions.filter { !skipped.contains($0.id) }
    let sessionsByDay = Dictionary(grouping: sessions) { calendar.startOfDay(for: $0.date) }
    let completedRuns = snapshot.runs.filter {
      isCompleted($0, at: now) && !deletedRunIDs.contains($0.id)
    }
    let runsByDay = Dictionary(grouping: completedRuns) { calendar.startOfDay(for: $0.start) }
    let runsByID = Dictionary(uniqueKeysWithValues: completedRuns.map { ($0.id, $0) })

    for day in sessionsByDay.keys.sorted() {
      guard let daySessions = sessionsByDay[day], daySessions.count == 1,
        let session = daySessions.first, result.sessions[session.id] == nil,
        !result.excludedFromAutoLink.contains(session.id)
      else { continue }
      let candidates = runsByDay[day, default: []].filter {
        isUnclaimed($0, for: session.id, state: result, runsByID: runsByID)
          && isComparable($0, to: session, metrics: snapshot.metrics[$0.id])
      }
      guard candidates.count == 1, let run = candidates.first else { continue }
      result.sessions[session.id] = CoachRunLink(runID: run.id)
    }
    return result
  }

  /// Manual linking can match a run from a different day. Another plan session
  /// may already claim the run through a different HealthKit source.
  public static func manualCandidates(
    for sessionID: UUID, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot, now: Date
  ) -> [RunData] {
    let completed = snapshot.runs.filter { isCompleted($0, at: now) }
    let runsByID = Dictionary(uniqueKeysWithValues: completed.map { ($0.id, $0) })
    return completed.filter { isUnclaimed($0, for: sessionID, state: state, runsByID: runsByID) }
  }

  public static func linkManually(
    runID: UUID, sessionID: UUID, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot, now: Date
  ) -> CoachRunLinks? {
    guard manualCandidates(for: sessionID, state: state, snapshot: snapshot, now: now)
      .contains(where: { $0.id == runID })
    else { return nil }
    var result = state
    if result.sessions[sessionID]?.runID != runID {
      result.sessions[sessionID] = CoachRunLink(runID: runID)
    }
    // Retain a prior explicit unlink until the user selects another workout.
    result.excludedFromAutoLink.remove(sessionID)
    return result
  }

  /// Only a comparable whole-run duration or distance counts. Summary imports
  /// don't establish that the runner followed the individual workout steps.
  private static func isComparable(_ run: RunData, to session: CoachSession, metrics: MeasuredMetrics?) -> Bool {
    if let duration = session.plannedMinutes {
      let seconds = metrics?.movingSeconds ?? RunCalculator.metrics(run).movingSeconds
      return agrees(seconds, target: Double(duration) * 60)
    }
    guard let distance = session.plannedDistanceMeters,
      let actual = metrics?.distanceMeters ?? run.distanceMeters
    else { return false }
    return agrees(actual, target: Double(distance))
  }

  private static func agrees(_ actual: Double, target: Double) -> Bool {
    actual.isFinite && actual > 0 && target > 0 && abs(actual - target) <= target * 0.2
  }

  private static func isCompleted(_ run: RunData, at now: Date) -> Bool {
    run.start < run.end && run.end <= now && run.duration.isFinite && run.duration > 0
  }

  private static func isUnclaimed(
    _ run: RunData, for sessionID: UUID, state: CoachRunLinks, runsByID: [UUID: RunData]
  ) -> Bool {
    !state.sessions.contains { id, link in
      guard id != sessionID else { return false }
      if link.runID == run.id { return true }
      guard let linked = runsByID[link.runID] else { return false }
      return abs(run.start.timeIntervalSince(linked.start)) <= 60
        && abs(run.end.timeIntervalSince(linked.end)) <= 60
        && abs(run.duration - linked.duration) <= 60
    }
  }
}
