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
  // An older persisted link has no provenance. Keep it as a confirmed choice.
  fileprivate var automaticSessions: Set<UUID>?
  fileprivate var pendingReviews: [UUID: CoachPendingRunReview]?

  public init() {}

  public func needsReview(sessionID: UUID) -> Bool {
    pendingReviews?[sessionID] != nil
  }

  public mutating func unlink(sessionID: UUID) {
    let active = sessions.removeValue(forKey: sessionID)
    let pending = removePendingReview(sessionID)?.previous
    clearAutomatic(sessionID)
    if let active { discardUnclaimedFootprint(active.runID) }
    if let pending { discardUnclaimedFootprint(pending.runID) }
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

  fileprivate mutating func link(_ run: RunData, sessionID: UUID, automatic: Bool, effort: Int? = nil) {
    let prior = sessions.updateValue(CoachRunLink(runID: run.id, effort: effort), forKey: sessionID)
    let pending = removePendingReview(sessionID)?.previous
    if automatic {
      if automaticSessions == nil { automaticSessions = [] }
      automaticSessions?.insert(sessionID)
    } else {
      clearAutomatic(sessionID)
    }
    if let prior { discardUnclaimedFootprint(prior.runID) }
    if let pending { discardUnclaimedFootprint(pending.runID) }
    remember(run)
  }

  fileprivate mutating func deferMatch(sessionID: UUID) {
    if pendingReviews == nil { pendingReviews = [:] }
    pendingReviews?[sessionID] = CoachPendingRunReview(previous: sessions.removeValue(forKey: sessionID))
    clearAutomatic(sessionID)
  }

  fileprivate mutating func discardDeletedPendingMatches(_ ids: Set<UUID>) {
    for (sessionID, review) in pendingReviews ?? [:] {
      guard let previous = review.previous, ids.contains(previous.runID) else { continue }
      pendingReviews?[sessionID] = CoachPendingRunReview(previous: nil)
      discardUnclaimedFootprint(previous.runID)
    }
  }

  private mutating func clearAutomatic(_ sessionID: UUID) {
    automaticSessions?.remove(sessionID)
    if automaticSessions?.isEmpty == true { automaticSessions = nil }
  }

  private mutating func removePendingReview(_ sessionID: UUID) -> CoachPendingRunReview? {
    let review = pendingReviews?.removeValue(forKey: sessionID)
    if pendingReviews?.isEmpty == true { pendingReviews = nil }
    return review
  }

  private mutating func discardUnclaimedFootprint(_ id: UUID) {
    guard !sessions.values.contains(where: { $0.runID == id }),
      pendingReviews?.values.contains(where: { $0.previous?.runID == id }) != true
    else { return }
    footprints?.removeValue(forKey: id)
    if footprints?.isEmpty == true { footprints = nil }
  }
}

fileprivate struct CoachPendingRunReview: Codable, Equatable, Sendable {
  let previous: CoachRunLink?
}

fileprivate struct CoachRunFootprint: Codable, Equatable, Sendable {
  static let tolerance: TimeInterval = 60
  let start: Date
  let end: Date
  let duration: Double

  init(_ run: RunData) {
    start = run.start
    end = run.end
    duration = run.duration
  }

  func matches(_ other: Self) -> Bool {
    abs(start.timeIntervalSince(other.start)) <= Self.tolerance
      && abs(end.timeIntervalSince(other.end)) <= Self.tolerance
      && abs(duration - other.duration) <= Self.tolerance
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
    deletedRunIDs: Set<UUID>, now: Date, activatedAt: Date? = nil
  ) -> CoachRunLinks {
    var result = state
    for (sessionID, link) in state.sessions where deletedRunIDs.contains(link.runID) {
      result.unlink(sessionID: sessionID)
    }
    result.discardDeletedPendingMatches(deletedRunIDs)
    guard let timeZone = TimeZone(identifier: plan.request.timeZoneIdentifier) else { return result }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let sessions = plan.sessions.filter { !skipped.contains($0.id) }
    let sessionsByDay = Dictionary(grouping: sessions) { calendar.startOfDay(for: $0.date) }
    let legacyFirstDay = calendar.startOfDay(for: plan.startDate)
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
        let session = daySessions.first, activatedAt != nil || day > legacyFirstDay,
        !result.excludedFromAutoLink.contains(session.id), !result.needsReview(sessionID: session.id)
      else { continue }
      let linked = result.sessions[session.id]
      guard linked == nil || result.automaticSessions?.contains(session.id) == true else { continue }
      let candidates = runsByDay[day, default: []].filter {
        $0.start >= (activatedAt ?? .distantPast)
          && isUnclaimed($0, for: session.id, state: result, runsByID: runsByID)
          && isComparable($0, to: session, metrics: snapshot.metrics[$0.id])
      }
      if let linked {
        // A partial sync can contain a second workout without the original match.
        if candidates.contains(where: { !representsSameRun($0.id, linked.runID, state: result, runsByID: runsByID) }) {
          result.deferMatch(sessionID: session.id)
        }
      } else {
        let unique = distinctRuns(candidates, snapshot: snapshot)
        if unique.count > 1 {
          result.deferMatch(sessionID: session.id)
        } else if let run = unique.first {
          result.link(run, sessionID: session.id, automatic: true)
        }
      }
    }
    return result
  }

  /// Manual linking can match a run from a different day. Another plan session
  /// may already claim the run through a different HealthKit source.
  public static func manualCandidates(
    for sessionID: UUID, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot, now: Date
  ) -> [RunData] {
    let candidates = unclaimedRuns(for: sessionID, state: state, snapshot: snapshot, now: now)
    let previous = state.sessions[sessionID] ?? state.pendingReviews?[sessionID]?.previous
    return distinctRuns(candidates, snapshot: snapshot, preferring: previous?.runID).sorted {
      $0.start == $1.start ? $0.id.uuidString < $1.id.uuidString : $0.start > $1.start
    }
  }

  public static func linkManually(
    runID: UUID, sessionID: UUID, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot, now: Date
  ) -> CoachRunLinks? {
    guard let run = unclaimedRuns(for: sessionID, state: state, snapshot: snapshot, now: now)
      .first(where: { $0.id == runID })
    else { return nil }
    let runsByID = Dictionary(uniqueKeysWithValues: snapshot.runs.map { ($0.id, $0) })
    let previous = state.sessions[sessionID] ?? state.pendingReviews?[sessionID]?.previous
    let effort = previous.flatMap {
      representsSameRun(run.id, $0.runID, state: state, runsByID: runsByID) ? $0.effort : nil
    }
    var result = state
    result.link(run, sessionID: sessionID, automatic: false, effort: effort)
    // Retain a prior explicit unlink until the user selects another workout.
    result.excludedFromAutoLink.remove(sessionID)
    return result
  }

  /// An alternate HealthKit recording can supply metrics if the exact linked
  /// UUID is absent from this read. Keep the persisted selection and check-in.
  public static func availableLink(
    _ link: CoachRunLink, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot
  ) -> CoachRunLink? {
    if snapshot.runs.contains(where: { $0.id == link.runID }) { return link }
    guard let footprint = state.footprints?[link.runID] else { return nil }
    let copies = snapshot.runs.filter { footprint.matches(CoachRunFootprint($0)) }
    guard let copy = bestRecording(copies, snapshot: snapshot, preferring: nil) else { return nil }
    return CoachRunLink(runID: copy.id, effort: link.effort)
  }

  /// Keep one recording per physical workout. Prefer the supplied reference ID,
  /// then measured distance and available samples, with stable tie breaking.
  public static func distinctRuns(
    _ runs: [RunData], snapshot: RunAnalyticsSnapshot, preferring runID: UUID? = nil
  ) -> [RunData] {
    let ordered = runs.sorted {
      $0.start == $1.start ? $0.id.uuidString < $1.id.uuidString : $0.start < $1.start
    }
    var groups: [[RunData]] = []
    for run in ordered {
      let footprint = CoachRunFootprint(run)
      let near = groups.indices.reversed().prefix(while: {
        run.start.timeIntervalSince(groups[$0][0].start) <= CoachRunFootprint.tolerance
      })
      if let index = near.first(where: { index in
        groups[index].allSatisfy { footprint.matches(CoachRunFootprint($0)) }
      }) {
        groups[index].append(run)
      } else {
        groups.append([run])
      }
    }
    return groups.compactMap { bestRecording($0, snapshot: snapshot, preferring: runID) }
  }

  private static func bestRecording(
    _ runs: [RunData], snapshot: RunAnalyticsSnapshot, preferring runID: UUID?
  ) -> RunData? {
    func score(_ run: RunData) -> Int {
      let distance = snapshot.metrics[run.id]?.distanceMeters ?? run.distanceMeters ?? 0
      let samples = [!run.distances.isEmpty, !run.heartRate.isEmpty, !run.route.isEmpty].filter { $0 }.count
      return (distance.isFinite && distance > 0 ? 4 : 0) + samples
    }
    if let runID, let preferred = runs.first(where: { $0.id == runID }) { return preferred }
    return runs.min {
      let first = score($0), second = score($1)
      return first == second ? $0.id.uuidString < $1.id.uuidString : first > second
    }
  }

  private static func unclaimedRuns(
    for sessionID: UUID, state: CoachRunLinks, snapshot: RunAnalyticsSnapshot, now: Date
  ) -> [RunData] {
    let completed = snapshot.runs.filter { isCompleted($0, at: now) }
    let runsByID = Dictionary(uniqueKeysWithValues: completed.map { ($0.id, $0) })
    return completed.filter { isUnclaimed($0, for: sessionID, state: state, runsByID: runsByID) }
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
