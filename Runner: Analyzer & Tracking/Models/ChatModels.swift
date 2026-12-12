import Foundation
import RunCore
import SwiftData

enum ChatMessageRole: String, Codable, Sendable, Equatable {
  case user, assistant
}

enum ChatMessageStatus: String, Codable, Sendable {
  case preparing, streaming, completed, stopped, failed
}

@Model final class ChatConversation {
  @Attribute(.unique) var id: UUID
  var title: String
  var createdAt: Date
  var updatedAt: Date
  var draftText: String = ""
  var contextData: Data?
  var ownerUID: String?
  var modeRaw: String = "legacyDemo"
  @Relationship(deleteRule: .cascade, inverse: \ChatMessage.conversation)
  var messages: [ChatMessage] = []

  init(id: UUID = UUID(), title: String, createdAt: Date = Date(), contextData: Data? = nil,
    ownerUID: String? = nil, modeRaw: String = "legacyDemo") {
    self.id = id
    self.title = title
    self.createdAt = createdAt
    updatedAt = createdAt
    self.contextData = contextData
    self.ownerUID = ownerUID
    self.modeRaw = modeRaw
  }

  var runContext: ChatRunContext? {
    contextData.flatMap { try? JSONDecoder().decode(ChatRunContext.self, from: $0) }
  }
}

@Model final class ChatMessage {
  @Attribute(.unique) var id: UUID
  var roleRaw: String
  var text: String
  var createdAt: Date
  var position: Int
  var statusRaw: String
  var conversation: ChatConversation?
  var requestData: Data?

  init(
    id: UUID = UUID(), role: ChatMessageRole, text: String = "", createdAt: Date = Date(),
    position: Int, status: ChatMessageStatus = .completed, conversation: ChatConversation? = nil
  ) {
    self.id = id
    roleRaw = role.rawValue
    self.text = text
    self.createdAt = createdAt
    self.position = position
    statusRaw = status.rawValue
    self.conversation = conversation
  }

  var isUser: Bool { roleRaw == ChatMessageRole.user.rawValue }
  var status: ChatMessageStatus {
    get { ChatMessageStatus(rawValue: statusRaw) ?? .failed }
    set { statusRaw = newValue.rawValue }
  }
}

/// Compact immutable measurements: no route coordinates, raw Health samples or source/device identifiers.
struct ChatRunSplit: Codable, Sendable, Equatable, Identifiable {
  let index: Int
  let distanceMeters: Double
  let movingSeconds: Double
  let averagePaceSecondsPerKm: Double
  let averageHeartRate: Double?
  let averagePowerWatts: Double?
  let averageCadenceStepsPerMinute: Double?
  var id: Int { index }
}

extension ChatRunSplit {
  init(from decoder: Decoder) throws {
    var c = try decoder.unkeyedContainer()
    index = try c.decode(Int.self)
    distanceMeters = try c.decode(Double.self)
    movingSeconds = try c.decode(Double.self)
    averagePaceSecondsPerKm = try c.decode(Double.self)
    averageHeartRate = try c.decodeIfPresent(Double.self)
    averagePowerWatts = try c.decodeIfPresent(Double.self)
    averageCadenceStepsPerMinute = try c.decodeIfPresent(Double.self)
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.unkeyedContainer()
    try c.encode(index); try c.encode(distanceMeters); try c.encode(movingSeconds)
    try c.encode(averagePaceSecondsPerKm)
    if let averageHeartRate { try c.encode(averageHeartRate) } else { try c.encodeNil() }
    if let averagePowerWatts { try c.encode(averagePowerWatts) } else { try c.encodeNil() }
    if let averageCadenceStepsPerMinute { try c.encode(averageCadenceStepsPerMinute) } else { try c.encodeNil() }
  }
}

struct ChatPacePoint: Codable, Sendable, Equatable {
  let elapsedSeconds: Double
  let distanceMeters: Double?
  let secondsPerKm: Double
  let segment: Int
}
extension ChatPacePoint {
  init(from decoder: Decoder) throws {
    var c = try decoder.unkeyedContainer()
    elapsedSeconds = try c.decode(Double.self)
    distanceMeters = try c.decodeIfPresent(Double.self)
    secondsPerKm = try c.decode(Double.self)
    segment = try c.decode(Int.self)
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.unkeyedContainer()
    try c.encode(elapsedSeconds)
    if let distanceMeters { try c.encode(distanceMeters) } else { try c.encodeNil() }
    try c.encode(secondsPerKm); try c.encode(segment)
  }
}
struct ChatHeartRatePoint: Codable, Sendable, Equatable {
  let secondsAfterEnd: Double
  let bpm: Double
}
extension ChatHeartRatePoint {
  init(from decoder: Decoder) throws {
    var c = try decoder.unkeyedContainer()
    secondsAfterEnd = try c.decode(Double.self); bpm = try c.decode(Double.self)
  }
  func encode(to encoder: Encoder) throws {
    var c = encoder.unkeyedContainer(); try c.encode(secondsAfterEnd); try c.encode(bpm)
  }
}
struct ChatHeartRateZone: Codable, Sendable, Equatable, Identifiable {
  let zone: Int
  let lowerBoundBpm: Double?
  let upperBoundBpm: Double?
  let seconds: Double
  var id: Int { zone }
}

struct ChatRunContext: Codable, Sendable, Equatable {
  let isSample: Bool
  let date: Date
  let runID: UUID?
  let distanceMeters: Double?
  let movingSeconds: Double?
  let averagePaceSecondsPerKm: Double?
  let averageHeartRate: Double?
  let pacingVariation: Double?
  let unitRaw: String
  let language: AppLanguage
  // Optional fields decode absent for conversations and workouts saved by earlier releases.
  var elapsedSeconds: Double?
  var activeEnergyKcal: Double?
  var totalEnergyKcal: Double?
  var elevationGainMeters: Double?
  var maxHeartRate: Double?
  var averagePowerWatts: Double?
  var averageCadenceStepsPerMinute: Double?
  var perceivedEffort: Double?
  var sourceName: String?
  var indoor: Bool?
  var splits: [ChatRunSplit]?
  var totalSplitCount: Int?
  var paceSeries: [ChatPacePoint]?
  var heartRateCoverage: Double?
  var belowZoneOneSeconds: Double?
  var heartRateZones: [ChatHeartRateZone]?
  var heartRateZoneSource: String?
  var postWorkoutHeartRate: [ChatHeartRatePoint]?
  var weatherTemperatureCelsius: Double?
  var weatherHumidityPercent: Double?

  var hasMoreSplits: Bool { (totalSplitCount ?? splits?.count ?? 0) > (splits?.count ?? 0) }

  var hasRecordedHeartRateZones: Bool {
    ["appleSystem", "appleUser", "appleApp"].contains(heartRateZoneSource ?? "")
      && heartRateZones?.isEmpty == false
  }

  /// Keep historical zone thresholds stable, while allowing an older calculated
  /// attachment to be upgraded when its recorded Apple group becomes available.
  func preservingWorkoutZones(from previous: ChatRunContext) -> ChatRunContext {
    var result = self
    if previous.heartRateZones != nil,
      previous.hasRecordedHeartRateZones || !hasRecordedHeartRateZones
    {
      result.heartRateZones = previous.heartRateZones
      result.heartRateZoneSource = previous.heartRateZoneSource
      result.belowZoneOneSeconds = previous.belowZoneOneSeconds
      // Calculated zone time and coverage were derived together. Apple's recorded
      // time-in-zone is independent of the available raw heart-rate sample coverage.
      if !previous.hasRecordedHeartRateZones { result.heartRateCoverage = previous.heartRateCoverage }
    }
    return result
  }

  static func make(snapshot: RunAnalyticsSnapshot, units: UnitSystem,
    zones: HeartRateZones? = nil) -> ChatRunContext {
    let latestImport = snapshot.runs.max {
      let lhs = $0.firstImportedAt ?? $0.importedAt
      let rhs = $1.firstImportedAt ?? $1.importedAt
      if lhs != rhs { return lhs < rhs }
      if $0.start != $1.start { return $0.start < $1.start }
      return $0.id.uuidString > $1.id.uuidString
    }
    guard let run = latestImport else {
      return ChatRunContext(
        isSample: true, date: Date(), runID: nil, distanceMeters: 5000, movingSeconds: 1500,
        averagePaceSecondsPerKm: 300, averageHeartRate: 145, pacingVariation: 0.04,
        unitRaw: units.rawValue, language: .current)
    }
    return make(run: run, measured: snapshot.metrics[run.id], units: units, zones: zones)
  }

  /// Resolve a device-history choice without falling back to a different workout.
  static func make(snapshot: RunAnalyticsSnapshot, runID: UUID, units: UnitSystem,
    zones: HeartRateZones? = nil) -> ChatRunContext? {
    guard let run = snapshot.runs.first(where: { $0.id == runID }) else { return nil }
    return make(run: run, measured: snapshot.metrics[run.id], units: units, zones: zones)
  }

  private static func make(run: RunData, measured: MeasuredMetrics?, units: UnitSystem,
    zones: HeartRateZones?) -> ChatRunContext {
    var result = ChatRunContext(
      isSample: false, date: run.start, runID: run.id,
      distanceMeters: finite(measured?.distanceMeters),
      movingSeconds: finite(measured?.movingSeconds),
      averagePaceSecondsPerKm: finite(measured?.averagePaceSecondsPerKm, positive: true),
      averageHeartRate: finite(measured?.averageHeartRate, positive: true),
      pacingVariation: measured?.pacingCoefficientOfVariation.flatMap { $0.isFinite && $0 >= 0 ? ($0 * 10_000).rounded() / 10_000 : nil },
      unitRaw: units.rawValue, language: .current)
    result.elapsedSeconds = finite(measured?.elapsedSeconds)
    result.activeEnergyKcal = recordedCalories(measured?.activeEnergyKcal)
    result.totalEnergyKcal = recordedCalories(run.totalEnergyKcal)
    result.elevationGainMeters = finite(measured?.elevationGainMeters)
    result.maxHeartRate = finite(measured?.maxHeartRate, positive: true)
    result.averagePowerWatts = finite(WorkoutSummaryMetrics.averagePower(run))
    result.averageCadenceStepsPerMinute = WorkoutSummaryMetrics.averageCadence(run)
    result.perceivedEffort = run.perceivedEffort.flatMap { (1...10).contains($0) ? finite($0) : nil }
    // Health source names can contain a device owner's name. Share only the import origin.
    result.sourceName = run.sourceBundle.isEmpty ? nil : "Apple Health"
    result.indoor = run.indoor
    result.weatherTemperatureCelsius = run.weatherTemperatureCelsius.flatMap {
      $0.isFinite && (-100...70).contains($0) ? rounded($0) : nil
    }
    result.weatherHumidityPercent = run.weatherHumidityPercent.flatMap {
      $0.isFinite && (0...100).contains($0) ? rounded($0) : nil
    }
    if let timeline = DistanceTimeline(run) {
      var offset = 0.0
      let allSplits = RunCalculator.splits(run, length: units.metersPerUnit).compactMap { split -> ChatRunSplit? in
        defer { offset += split.distanceMeters }
        guard split.pace.isFinite, rounded(split.pace) > 0,
          rounded(split.distanceMeters) > 0, rounded(split.movingSeconds) > 0,
          let start = timeline.time(at: offset, starting: true),
          let end = timeline.time(at: min(offset + split.distanceMeters, timeline.intervals.last?.toMeters ?? 0), starting: false)
        else { return nil }
        return ChatRunSplit(index: split.index, distanceMeters: rounded(split.distanceMeters),
          movingSeconds: rounded(split.movingSeconds), averagePaceSecondsPerKm: rounded(split.pace),
          averageHeartRate: finite(split.averageHeartRate),
          averagePowerWatts: finite(WorkoutSummaryMetrics.averagePower(run, from: start, to: end)),
          averageCadenceStepsPerMinute: finite(WorkoutSummaryMetrics.averageCadence(run, from: start, to: end)))
      }
      result.totalSplitCount = allSplits.count
      if !allSplits.isEmpty { result.splits = representative(allSplits, limit: 64) }
    }
    var segmentIDs: [Int: Int] = [:]
    let pace = RecordedSeries.make(run, metric: .pace, limit: 64).points.compactMap { point -> ChatPacePoint? in
      guard point.elapsedSeconds.isFinite, point.elapsedSeconds >= 0,
        point.value.isFinite, point.value > 0, point.value <= 36_000 else { return nil }
      let segment = segmentIDs[point.segment] ?? segmentIDs.count
      segmentIDs[point.segment] = segment
      return ChatPacePoint(elapsedSeconds: rounded(point.elapsedSeconds),
        distanceMeters: finite(point.distanceMeters), secondsPerKm: rounded(point.value), segment: segment)
    }
    if !pace.isEmpty { result.paceSeries = pace }
    result.heartRateCoverage = measured.map { ($0.heartRateCoverage * 100).rounded() / 100 }
    if let recorded = run.recordedHeartRateZones, recorded.isValid {
      result.heartRateZones = recorded.zones.map { zone in
        ChatHeartRateZone(zone: zone.index, lowerBoundBpm: zone.lowerBoundBpm,
          upperBoundBpm: zone.upperBoundBpm, seconds: zone.seconds)
      }
      switch recorded.source {
      case .system: result.heartRateZoneSource = "appleSystem"
      case .user: result.heartRateZoneSource = "appleUser"
      case .app: result.heartRateZoneSource = "appleApp"
      }
      // Apple's first zone already includes all values below its upper boundary.
      result.belowZoneOneSeconds = nil
    } else if let zones, let distribution = ZoneDistribution.make(run: run, zones: zones), distribution.coverage > 0 {
      result.heartRateZoneSource = "runnerCalculated"
      result.heartRateZones = (1...5).map { zone in
        ChatHeartRateZone(zone: zone, lowerBoundBpm: rounded(zones.boundaries[zone - 1]),
          upperBoundBpm: zone < 5 ? rounded(zones.boundaries[zone]) : nil,
          seconds: rounded(distribution.seconds[zone]))
      }
      result.belowZoneOneSeconds = rounded(distribution.seconds[0])
      result.heartRateCoverage = (distribution.coverage * 100).rounded() / 100
    }
    let recovery = (run.postWorkoutHeartRate ?? []).sorted { $0.start < $1.start }.compactMap { value -> ChatHeartRatePoint? in
      let seconds = value.start.timeIntervalSince(run.end)
      guard seconds.isFinite, (0...120).contains(seconds), value.value.isFinite,
        (25...250).contains(value.value) else { return nil }
      return ChatHeartRatePoint(secondsAfterEnd: rounded(seconds), bpm: rounded(value.value))
    }
    if !recovery.isEmpty { result.postWorkoutHeartRate = representative(recovery, limit: 16) }
    return result
  }

  private static func representative<T>(_ values: [T], limit: Int) -> [T] {
    guard values.count > limit else { return values }
    return (0..<limit).map { values[Int((Double($0) * Double(values.count - 1) / Double(limit - 1)).rounded())] }
  }
  private static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
  private static func finite(_ value: Double?, positive: Bool = false) -> Double? {
    guard let value, value.isFinite, positive ? value > 0 : value >= 0 else { return nil }
    return rounded(value)
  }

  private static func recordedCalories(_ value: Double?) -> Double? {
    value.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
  }

  var units: UnitSystem { UnitSystem(rawValue: unitRaw) ?? .metric }
  var distanceText: String {
    guard let distanceMeters else { return "Chat.value.unavailable".localized(language: language) }
    let value = String(format: "%.2f", locale: language.locale, distanceMeters / units.metersPerUnit)
    return "\(value) \(units.distanceUnit)"
  }
  var durationText: String {
    movingSeconds.map(UnitSystem.duration) ?? "Chat.value.unavailable".localized(language: language)
  }
  var paceText: String {
    guard let averagePaceSecondsPerKm else {
      return "Chat.value.unavailable".localized(language: language)
    }
    return "\(units.pace(averagePaceSecondsPerKm)) /\(units.distanceUnit)"
  }
  var heartRateText: String {
    guard let averageHeartRate else { return "Chat.value.unavailable".localized(language: language) }
    return format("Chat.value.heartRate", String(Int(averageHeartRate.rounded())))
  }
  var variationText: String? {
    pacingVariation.map { String(format: "%.0f%%", locale: language.locale, $0 * 100) }
  }
  var sourceLabel: String {
    (isSample ? "Chat.context.sample" : "Chat.context.local").localized(language: language)
  }
  func format(_ key: String, _ values: CVarArg...) -> String {
    String(format: key.localized(language: language), locale: language.locale, arguments: values)
  }
}

enum ChatIntent: String, CaseIterable, Sendable {
  case performance, improvements, takeaways, pace, unsupported
  var titleKey: String { "Chat.prompt.\(rawValue)" }
  static var suggestions: [ChatIntent] { [.performance, .improvements, .takeaways, .pace] }

  static func classify(_ prompt: String) -> ChatIntent {
    let value = prompt.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    if ["improv", "better", "verbess", "steigern", "optimier"].contains(where: value.contains) {
      return .improvements
    }
    if ["pace", "pacing", "tempo", "geschwindigkeit"].contains(where: value.contains) {
      return .pace
    }
    if ["takeaway", "summary", "fazit", "zusammen", "erkenntnis"].contains(where: value.contains) {
      return .takeaways
    }
    if ["perform", "leistung", "analys", "latest", "last run", "letzten lauf"].contains(where: value.contains) {
      return .performance
    }
    return .unsupported
  }
}


/// Bounded transcript supplied as data; clients cannot supply developer/system instructions.
struct ChatHistoryMessage: Codable, Sendable, Equatable {
  let role: ChatMessageRole
  let text: String
}

/// The owner UID is used locally to obtain credentials and is never included in the wire payload.
struct ChatRequest: Codable, Sendable {
  static let maximumEncodedBytes = 7_000
  var ownerUID: String = ""
  let conversationId: UUID
  var requestId: UUID
  let prompt: String
  var history: [ChatHistoryMessage]
  let profile: RunnerChatProfile
  var workout: ChatRunContext?
  let language: AppLanguage
  let consentVersion: String

  enum CodingKeys: String, CodingKey {
    case conversationId, requestId, prompt, history, profile, workout, language, consentVersion
  }
}


extension ChatRequest {
  /// Keep full card details locally; omit oldest history, then use representative
  /// measurements only when the encoded request would exceed the bounded API input.
  /// Stored retry requests are immutable and must never be rebuilt from current data.
  func boundedForTransport() throws -> ChatRequest {
    var result = self
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = .sortedKeys
    func size() throws -> Int { try encoder.encode(result).count }
    while result.history.first?.role == .assistant { result.history.removeFirst() }
    while try size() > Self.maximumEncodedBytes, !result.history.isEmpty {
      result.history.removeFirst()
      while result.history.first?.role == .assistant { result.history.removeFirst() }
    }
    while try size() > Self.maximumEncodedBytes, var workout = result.workout {
      if let points = workout.paceSeries, points.count > 8 {
        workout.paceSeries = Self.sample(points, limit: max(8, points.count / 2))
      } else if let splits = workout.splits, splits.count > 4 {
        workout.totalSplitCount = max(workout.totalSplitCount ?? 0, splits.count)
        workout.splits = Self.sample(splits, limit: max(4, splits.count / 2))
      } else if let points = workout.paceSeries, points.count > 2 {
        workout.paceSeries = Self.sample(points, limit: 2)
      } else if let splits = workout.splits, splits.count > 2 {
        workout.totalSplitCount = max(workout.totalSplitCount ?? 0, splits.count)
        workout.splits = Self.sample(splits, limit: 2)
      } else if let points = workout.postWorkoutHeartRate, points.count > 2 {
        workout.postWorkoutHeartRate = Self.sample(points, limit: 2)
      } else { break }
      result.workout = workout
    }
    guard try size() <= Self.maximumEncodedBytes else { throw ChatServiceError.invalidResponse }
    return result
  }
  private static func sample<T>(_ values: [T], limit: Int) -> [T] {
    guard values.count > limit else { return values }
    return (0..<limit).map { values[Int((Double($0) * Double(values.count - 1) / Double(limit - 1)).rounded())] }
  }
}
