import Foundation
import RunCore
import SwiftUI

struct CoachPlanState: Codable, Equatable {
  var plan: CoachPlan
  var skipped: Set<UUID> = []
  var prescribedRest: Set<UUID>?
  var edited: Set<UUID> = []
  var reviews: CoachRunLinks?
  var activatedAt: Date?
  var handledEvidence: CoachAdjustment.Evidence?

  var inactiveSessions: Set<UUID> { skipped.union(prescribedRest ?? []) }

  func disposition(for sessionID: UUID) -> CoachSessionDisposition? {
    if prescribedRest?.contains(sessionID) == true { return .rest }
    return skipped.contains(sessionID) ? .missed : nil
  }

  func hasPendingWorkout(_ sessionID: UUID) -> Bool {
    disposition(for: sessionID) == nil && reviews?.sessions[sessionID] == nil
      && reviews?.needsReview(sessionID: sessionID) != true
  }

  func upcomingSessions(from now: Date) -> [CoachSession] {
    let today = coachCalendar(for: plan).startOfDay(for: now)
    return plan.sessions.filter { $0.date >= today && hasPendingWorkout($0.id) }
  }
}

enum CoachSessionDisposition: String {
  case missed = "skipped"
  case rest
}

enum CoachPlanEdit: Equatable {
  case move(UUID, Date)
  case shorten(UUID, Int)
  case easy(UUID)
  case skip(UUID)
  case rest(UUID)

  var sessionID: UUID {
    switch self {
    case .move(let id, _), .shorten(let id, _), .easy(let id), .skip(let id), .rest(let id): id
    }
  }
}

struct CoachPlanPreview {
  let before: CoachSession
  let after: CoachSession?
  let baseRevision: Int
  fileprivate let state: CoachPlanState

  var disposition: CoachSessionDisposition? { state.disposition(for: before.id) }
}

enum CoachLocalError: LocalizedError {
  case unavailable
  case invalidChange
  case stale
  case storage

  var errorDescription: String? {
    switch self {
    case .unavailable: coachText("error.unavailable")
    case .invalidChange: coachText("error.invalidChange")
    case .stale: coachText("error.stale")
    case .storage: coachText("error.storage")
    }
  }
}

@MainActor final class CoachPlanStore: ObservableObject {
  @Published private(set) var state: CoachPlanState?
  @Published private(set) var canUndo = false
  @Published private(set) var loadError: String?

  private struct FileContents: Codable {
    let version: Int
    let state: CoachPlanState
    let previous: CoachPlanState?
  }

  private let url: URL
  private let now: () -> Date
  private var previous: CoachPlanState?

  init(url: URL, now: @escaping () -> Date = { AppRuntime.now }) {
    self.url = url
    self.now = now
    do {
      let contents = try JSONDecoder().decode(FileContents.self, from: Data(contentsOf: url))
      guard contents.version == 1 else { throw CoachLocalError.storage }
      state = contents.state
      previous = contents.previous
      canUndo = previous != nil
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return
    } catch {
      loadError = CoachLocalError.storage.localizedDescription
    }
  }

  static func local() -> CoachPlanStore {
    let directory: URL
    if AppRuntime.isFixture {
      let raw = ProcessInfo.processInfo.environment["RUNNER_TEST_ID"] ?? "preview"
      let key = String(raw.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64))
      directory = FileManager.default.temporaryDirectory.appendingPathComponent("RunnerCoachFixture-\(key)", isDirectory: true)
    } else {
      directory = URL.applicationSupportDirectory.appendingPathComponent("RunnerCoach", isDirectory: true)
    }
    return CoachPlanStore(url: directory.appendingPathComponent("plan.json"))
  }

  func start(_ plan: CoachPlan) throws {
    guard loadError == nil, state == nil else { throw CoachLocalError.unavailable }
    try save(CoachPlanState(plan: plan, activatedAt: now()), previous: nil)
  }

  func preview(_ edit: CoachPlanEdit) throws -> CoachPlanPreview {
    guard let current = state,
      let index = current.plan.sessions.firstIndex(where: { $0.id == edit.sessionID }),
      current.hasPendingWorkout(edit.sessionID)
    else { throw CoachLocalError.unavailable }
    let before = current.plan.sessions[index]
    let calendar = coachCalendar(for: current.plan)
    let today = calendar.startOfDay(for: now())
    guard before.kind != .race, before.date >= today else { throw CoachLocalError.unavailable }

    var next = current
    var after: CoachSession? = before
    switch edit {
    case .move(_, let requestedDay):
      let day = calendar.startOfDay(for: requestedDay)
      let weekday = calendar.component(.weekday, from: day)
      let offset = calendar.dateComponents([.day], from: current.plan.startDate, to: day).day ?? -1
      let originalOffset = calendar.dateComponents([.day], from: current.plan.startDate, to: before.date).day ?? -1
      guard day >= today, day >= current.plan.startDate, day < current.plan.goalDate,
        day != before.date, offset / 7 == originalOffset / 7,
        let availability = current.plan.request.availability.first(where: { $0.weekday == weekday }),
        let minutes = before.plannedMinutes, minutes <= availability.maximumMinutes,
        !current.plan.sessions.contains(where: { $0.date == day && current.disposition(for: $0.id) == nil }),
        respectsWorkoutSpacing(before, on: day, in: current, calendar: calendar)
      else { throw CoachLocalError.invalidChange }
      after?.date = day
    case .shorten(_, let minutes):
      guard let planned = before.plannedMinutes, minutes >= max(5, before.steps.count), minutes < planned else {
        throw CoachLocalError.invalidChange
      }
      let available = minutes - before.steps.count
      let original = planned - before.steps.count
      var consumed = 0
      after?.steps = before.steps.map { step in
        let start = consumed * available / original
        consumed += (step.minutes ?? 1) - 1
        let end = consumed * available / original
        return CoachWorkoutStep(kind: step.kind, minutes: 1 + end - start, effort: step.effort)
      }
    case .easy:
      guard let minutes = before.plannedMinutes, before.kind != .easy else { throw CoachLocalError.invalidChange }
      after?.kind = .easy
      after?.steps = [CoachWorkoutStep(kind: .run, minutes: minutes, effort: .easy)]
    case .skip:
      next.skipped.insert(before.id)
      after = nil
    case .rest:
      next.prescribedRest = (next.prescribedRest ?? []).union([before.id])
      after = nil
    }

    if let after { next.plan.sessions[index] = after }
    next.plan.sessions.sort { $0.date < $1.date }
    next.edited.insert(before.id)
    next.plan.revision += 1
    return CoachPlanPreview(before: before, after: after, baseRevision: current.plan.revision, state: next)
  }

  func apply(_ preview: CoachPlanPreview) throws {
    guard let current = state, current.plan.id == preview.state.plan.id,
      current.plan.revision == preview.baseRevision
    else { throw CoachLocalError.stale }
    let today = coachCalendar(for: current.plan).startOfDay(for: now())
    guard preview.before.date >= today, preview.after.map({ $0.date >= today }) ?? true else {
      throw CoachLocalError.stale
    }
    try save(preview.state, previous: current)
  }

  func preview(_ adjustment: CoachAdjustment) throws -> CoachPlanPreview {
    guard let current = state, current.plan.id == adjustment.planID,
      current.plan.revision == adjustment.baseRevision,
      !current.edited.contains(adjustment.sessionID)
    else { throw CoachLocalError.stale }
    let edit: CoachPlanEdit
    switch adjustment.change {
    case .shorten(let minutes): edit = .shorten(adjustment.sessionID, minutes)
    case .easy: edit = .easy(adjustment.sessionID)
    case .rest: edit = .rest(adjustment.sessionID)
    }
    let proposed = try preview(edit)
    var next = proposed.state
    next.handledEvidence = adjustment.evidence
    return CoachPlanPreview(
      before: proposed.before, after: proposed.after, baseRevision: proposed.baseRevision, state: next)
  }

  func undo() throws {
    guard let current = state, var restored = previous, restored.plan.id == current.plan.id else {
      throw CoachLocalError.unavailable
    }
    let calendar = coachCalendar(for: current.plan)
    let today = calendar.startOfDay(for: now())
    let previousSessions = Dictionary(uniqueKeysWithValues: restored.plan.sessions.map { ($0.id, $0) })
    for session in current.plan.sessions {
      guard let original = previousSessions[session.id] else { continue }
      let changed = session != original || current.disposition(for: session.id) != restored.disposition(for: session.id)
      if changed && (current.reviews?.sessions[session.id] != nil
        || current.reviews?.needsReview(sessionID: session.id) == true || session.date < today || original.date < today) {
        throw CoachLocalError.unavailable
      }
    }
    restored.reviews = current.reviews
    restored.plan.revision = current.plan.revision + 1
    try save(restored, previous: nil)
  }

  func reconcileRuns(snapshot: RunAnalyticsSnapshot, deletedRunIDs: Set<UUID>) throws {
    guard let current = state else { return }
    let next = CoachRunMatcher.reconcile(
      plan: current.plan, skipped: current.inactiveSessions, state: current.reviews ?? CoachRunLinks(),
      snapshot: snapshot, deletedRunIDs: deletedRunIDs, now: now(), activatedAt: current.activatedAt)
    try saveReviews(next)
  }

  func linkRun(_ runID: UUID, sessionID: UUID, snapshot: RunAnalyticsSnapshot) throws {
    guard let current = state, current.disposition(for: sessionID) == nil,
      current.plan.sessions.contains(where: { $0.id == sessionID }),
      let next = CoachRunMatcher.linkManually(
        runID: runID, sessionID: sessionID, state: current.reviews ?? CoachRunLinks(),
        snapshot: snapshot, now: now())
    else { throw CoachLocalError.unavailable }
    try saveReviews(next)
  }

  func unlinkRun(sessionID: UUID) throws {
    guard var reviews = state?.reviews, reviews.sessions[sessionID] != nil else { return }
    reviews.unlink(sessionID: sessionID)
    try saveReviews(reviews)
  }

  func recordEffort(_ effort: Int?, sessionID: UUID) throws {
    guard var reviews = state?.reviews, reviews.sessions[sessionID] != nil else { return }
    reviews.recordEffort(effort, sessionID: sessionID)
    try saveReviews(reviews)
  }

  func clear() throws {
    do {
      try FileManager.default.removeItem(at: url)
    } catch let error as CocoaError where error.code == .fileNoSuchFile {
      // Clearing an empty store is equivalent to clearing an existing one.
    }
    state = nil
    previous = nil
    canUndo = false
    loadError = nil
  }

  private func saveReviews(_ reviews: CoachRunLinks) throws {
    guard var next = state, reviews != (next.reviews ?? CoachRunLinks()) else { return }
    next.reviews = reviews
    next.plan.revision += 1
    try save(next, previous: previous)
  }

  private func save(_ state: CoachPlanState, previous: CoachPlanState?) throws {
    do {
      var directory = url.deletingLastPathComponent()
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try directory.setResourceValues(values)
      let contents = FileContents(version: 1, state: state, previous: previous)
      try JSONEncoder().encode(contents).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } catch {
      throw CoachLocalError.storage
    }
    self.state = state
    self.previous = previous
    canUndo = previous != nil
  }

  private func respectsWorkoutSpacing(_ session: CoachSession, on day: Date, in state: CoachPlanState,
    calendar: Calendar
  ) -> Bool {
    guard session.kind == .quality || session.kind == .longRun else { return true }
    return !state.plan.sessions.contains { other in
      guard other.id != session.id, state.disposition(for: other.id) == nil,
        other.kind == .quality || other.kind == .longRun || other.kind == .race,
        let gap = calendar.dateComponents([.day], from: day, to: other.date).day
      else { return false }
      return abs(gap) < 2
    }
  }
}

func coachCalendar(for plan: CoachPlan) -> Calendar {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = TimeZone(identifier: plan.request.timeZoneIdentifier) ?? AppRuntime.calendar.timeZone
  return calendar
}

func coachText(_ key: String) -> String {
  NSLocalizedString(key, tableName: "Coach", comment: "")
}
