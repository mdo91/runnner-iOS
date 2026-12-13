import Foundation

public struct CoachAdjustment: Equatable, Sendable {
  public enum Change: Equatable, Sendable {
    case shorten(minutes: Int)
    case easy
    case rest
  }

  public enum Evidence: Codable, Equatable, Sendable {
    case skipped(Date)
    case highEffort(Date, score: Int)

    public var date: Date {
      switch self {
      case .skipped(let date), .highEffort(let date, _): date
      }
    }
  }

  public let planID: UUID
  public let baseRevision: Int
  public let sessionID: UUID
  public let change: Change
  public let evidence: Evidence
}

public enum CoachAdjustmentEngine {
  /// Respond only to an explicit skip or a high check-in on a workout that
  /// wasn't prescribed as a quality effort. A missing import is not evidence.
  public static func propose(
    plan: CoachPlan, links: CoachRunLinks, skipped: Set<UUID>, prescribedRest: Set<UUID> = [], edited: Set<UUID>,
    snapshot: RunAnalyticsSnapshot, now: Date, handledEvidence: CoachAdjustment.Evidence? = nil
  ) -> CoachAdjustment? {
    guard let calendar = planCalendar(plan) else { return nil }
    let today = calendar.startOfDay(for: now)
    guard let recent = calendar.date(byAdding: .day, value: -7, to: today),
      let upcoming = calendar.date(byAdding: .day, value: 7, to: today)
    else { return nil }

    let evidence = plan.sessions.compactMap { session -> CoachAdjustment.Evidence? in
      guard !prescribedRest.contains(session.id) else { return nil }
      if skipped.contains(session.id), session.date <= today {
        return .skipped(session.date)
      }
      guard session.kind == .easy || session.kind == .longRun,
        let link = links.sessions[session.id], let effort = link.effort, effort >= 8,
        let run = snapshot.runs.first(where: { $0.id == link.runID }), run.end <= now
      else { return nil }
      return .highEffort(run.start, score: effort)
    }
    .filter { $0.date >= recent }
    .max { $0.date < $1.date }
    guard let evidence, evidence != handledEvidence else { return nil }

    let inactive = skipped.union(prescribedRest)
    let candidates = plan.sessions.filter {
      $0.date >= today && $0.date < upcoming && $0.date > evidence.date
        && $0.kind != .race && !inactive.contains($0.id) && !edited.contains($0.id)
        && links.sessions[$0.id] == nil && !links.needsReview(sessionID: $0.id)
    }
    .sorted { $0.date < $1.date }
    let nextHard = candidates.first { $0.kind == .quality || $0.kind == .longRun }
    guard let next = nextHard ?? candidates.first, let minutes = next.plannedMinutes else { return nil }

    let change: CoachAdjustment.Change
    if case .highEffort(_, let score) = evidence, score >= 9,
      let tomorrow = calendar.date(byAdding: .day, value: 1, to: today), next.date <= tomorrow {
      change = .rest
    } else if next.kind == .quality {
      change = .easy
    } else {
      let shortened = minutes - max(5, minutes / 5)
      change = shortened >= max(5, next.steps.count) ? .shorten(minutes: shortened) : .rest
    }
    return CoachAdjustment(
      planID: plan.id, baseRevision: plan.revision, sessionID: next.id, change: change, evidence: evidence)
  }
}

public struct CoachWeekRecap: Equatable, Sendable {
  public let week: Int
  public let plannedCount: Int
  public let linkedCount: Int
  public let duplicateLinkCount: Int
  public let skippedCount: Int
  public let restCount: Int
  public let awaitingMatchCount: Int
  public let actualMovingMinutes: Double?
  public let comparableRunCount: Int
  public let paceChangePercent: Double?

  public init?(
    plan: CoachPlan, links: CoachRunLinks, skipped: Set<UUID>, prescribedRest: Set<UUID> = [],
    snapshot: RunAnalyticsSnapshot, now: Date
  ) {
    guard let calendar = planCalendar(plan),
      let elapsedDays = calendar.dateComponents([.day], from: plan.startDate, to: calendar.startOfDay(for: now)).day,
      elapsedDays >= 0, let finalWeek = plan.sessions.map(\.week).max()
    else { return nil }
    let week = min(elapsedDays / 7 + 1, finalWeek)
    let sessions = plan.sessions.filter { $0.week == week }
    let restCount = sessions.filter { prescribedRest.contains($0.id) }.count
    let inactive = skipped.union(prescribedRest)
    let linked = sessions.filter { !inactive.contains($0.id) }.compactMap { links.sessions[$0.id] }
    let unique = CoachRunMatcher.distinctLinks(linked, state: links, snapshot: snapshot)
    let linkedIDs = Set(unique.compactMap {
      CoachRunMatcher.availableLink($0, state: links, snapshot: snapshot)?.runID
    })
    let moving = linkedIDs.compactMap { snapshot.metrics[$0]?.movingSeconds }
      .filter { $0.isFinite && $0 > 0 }
    let latestRun = snapshot.runs.first { linkedIDs.contains($0.id) }
    let baseline = latestRun.map {
      HistoricalBaseline.make(
        for: $0, history: CoachRunMatcher.distinctRuns(snapshot.runs, snapshot: snapshot, preferring: $0.id),
        vo2: [], recovery: [], metricsByRun: snapshot.metrics)
    }
    self.week = week
    plannedCount = sessions.count - restCount
    linkedCount = unique.count
    duplicateLinkCount = linked.count - unique.count
    skippedCount = sessions.filter { skipped.contains($0.id) && !prescribedRest.contains($0.id) }.count
    self.restCount = restCount
    awaitingMatchCount = sessions.filter {
      $0.date <= now && !inactive.contains($0.id) && links.sessions[$0.id] == nil
    }.count
    actualMovingMinutes = moving.isEmpty ? nil : moving.reduce(0, +) / 60
    comparableRunCount = baseline?.comparableRunCount ?? 0
    paceChangePercent = baseline?.paceChangePercent
  }
}

private func planCalendar(_ plan: CoachPlan) -> Calendar? {
  guard let timeZone = TimeZone(identifier: plan.request.timeZoneIdentifier) else { return nil }
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = timeZone
  return calendar
}
