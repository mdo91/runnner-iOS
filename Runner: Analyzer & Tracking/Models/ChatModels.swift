import Foundation
import RunCore
import SwiftData

enum ChatMessageRole: String, Codable, Sendable {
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
  @Relationship(deleteRule: .cascade, inverse: \ChatMessage.conversation)
  var messages: [ChatMessage] = []

  init(id: UUID = UUID(), title: String, createdAt: Date = Date(), contextData: Data? = nil) {
    self.id = id
    self.title = title
    self.createdAt = createdAt
    updatedAt = createdAt
    self.contextData = contextData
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

/// A small immutable summary: no route coordinates, raw Health samples, or live model references.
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

  static func make(snapshot: RunAnalyticsSnapshot, units: UnitSystem) -> ChatRunContext {
    guard let run = snapshot.runs.first else {
      return ChatRunContext(
        isSample: true, date: Date(), runID: nil, distanceMeters: 5000, movingSeconds: 1500,
        averagePaceSecondsPerKm: 300, averageHeartRate: 145, pacingVariation: 0.04,
        unitRaw: units.rawValue, language: .current)
    }
    let measured = snapshot.metrics[run.id]
    return ChatRunContext(
      isSample: false, date: run.start, runID: run.id,
      distanceMeters: finite(measured?.distanceMeters),
      movingSeconds: finite(measured?.movingSeconds),
      averagePaceSecondsPerKm: finite(measured?.averagePaceSecondsPerKm, positive: true),
      averageHeartRate: finite(measured?.averageHeartRate, positive: true),
      pacingVariation: finite(measured?.pacingCoefficientOfVariation),
      unitRaw: units.rawValue, language: .current)
  }

  private static func finite(_ value: Double?, positive: Bool = false) -> Double? {
    guard let value, value.isFinite, positive ? value > 0 : value >= 0 else { return nil }
    return value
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
    pacingVariation.map {
      String(format: "%.0f%%", locale: language.locale, $0 * 100)
    }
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
