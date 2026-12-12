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
  /// Minimal on-device evidence to reserve an already linked run even when the
  /// original HealthKit record is temporarily missing from the current snapshot.
  fileprivate var footprints: [UUID: CoachRunFootprint]?

  public init() {}

  public mutating func unlink(sessionID: UUID) {
    if let link = sessions.removeValue(forKey: sessionID) { discardUnclaimedFootprint(link.runID) }
    excludedFromAutoLink.insert(sessionID)
  }

  public mutating func recordEffort(_ effort: Int?, sessionID: UUID) {
    guard effort.map({ (1...10).contains($0) }) ?? true else { return }
    sessions[sessionID]?.effort = effort
  }

  fileprivate mutating func remember(_ run: RunData) {
    guard footprints?[run.id] == nil else { return }
    if footprints == nil { footprints = [:] }
    footprints?[run.id] = CoachRunFootprint(run)
  }

  fileprivate mutating func link(_ run: RunData, sessionID: UUID) {
    if sessions[sessionID]?.runID != run.id {
      let prior = sessions.updateValue(CoachRunLink(runID: run.id), forKey: sessionID)
      if let prior { discardUnclaimedFootprint(prior.runID) }
    }
    remember(run)
  }

  private mutating func discardUnclaimedFootprint(_ id: UUID) {
    guard !sessions.values.contains(where: { $0.runID == id }) else { return }
    footprints?.removeValue(forKey: id)
    if footprints?.isEmpty == true { footprints = nil }
  }
}

fileprivate struct CoachRunFootprint: Codable, Equatable, Sendable {
  let start: Date
  let end: Date
  let duration: Double

  init(_ run: RunData) {
    start = run.start
    end = run.end
    duration = run.duration
  }

  func matches(_ other: Self) -> Bool {
    abs(start.timeIntervalSince(other.start)) <= 60
      && abs(end.timeIntervalSince(other.end)) <= 60
      && abs(duration - other.duration) <= 60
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
    for link in result.sessions.values {
      if let run = runsByID[link.runID] { result.remember(run) }
    }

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
      result.link(run, sessionID: session.id)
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
    guard let run = manualCandidates(for: sessionID, state: state, snapshot: snapshot, now: now)
      .first(where: { $0.id == runID })
    else { return nil }
    var result = state
    result.link(run, sessionID: sessionID)
    // Retain a prior explicit unlink until the user selects another workout.
    result.excludedFromAutoLink.remove(sessionID)
    return result
  }

  /// Distinct workout recordings for a recap. Individual links stay editable;
  /// if duplicate recordings have different coverage, prefer measured data.
  static func distinctLinks(
    _ links: [CoachRunLink], state: CoachRunLinks, snapshot: RunAnalyticsSnapshot
  ) -> [CoachRunLink] {
    let runsByID = Dictionary(uniqueKeysWithValues: snapshot.runs.map { ($0.id, $0) })
    let ordered = links.filter { (snapshot.metrics[$0.runID]?.movingSeconds ?? 0) > 0 }
      + links.filter { (snapshot.metrics[$0.runID]?.movingSeconds ?? 0) <= 0 }
    var groups: [[CoachRunLink]] = []
    for link in ordered {
      let matches = groups.indices.filter { index in
        groups[index].contains { representsSameRun(link.runID, $0.runID, state: state, runsByID: runsByID) }
      }
      guard let first = matches.first else {
        groups.append([link])
        continue
      }
      groups[first].append(link)
      for index in matches.dropFirst().reversed() {
        let merged = groups.remove(at: index)
        groups[first].append(contentsOf: merged)
      }
    }
    return groups.compactMap(\.first)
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
      id != sessionID && representsSameRun(run.id, link.runID, state: state, runsByID: runsByID)
    }
  }

  private static func representsSameRun(
    _ first: UUID, _ second: UUID, state: CoachRunLinks, runsByID: [UUID: RunData]
  ) -> Bool {
    if first == second { return true }
    func footprints(for id: UUID) -> [CoachRunFootprint] {
      [runsByID[id].map(CoachRunFootprint.init), state.footprints?[id]].compactMap { $0 }
    }
    let other = footprints(for: second)
    return footprints(for: first).contains { footprint in other.contains(where: footprint.matches) }
  }
}
