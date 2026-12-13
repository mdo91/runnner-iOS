import Foundation
import RunCore

struct CoachAIRequest: Encodable, Equatable {
  static let consentVersion = "openai-coach-guest-v1"
  static let messageLimit = 2_000
  let requestId: UUID
  let message: String
  let language: String
  let consentVersion: String

  init?(message: String, language: AppLanguage, id: UUID = UUID()) {
    let cleaned = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleaned.isEmpty, cleaned.utf16.count <= Self.messageLimit else { return nil }
    requestId = id
    self.message = cleaned
    self.language = language.rawValue
    consentVersion = Self.consentVersion
  }
}

struct CoachAIReply: Decodable {
  let intent: CoachAIIntent
}

enum CoachAIIntent: Decodable, Equatable {
  case create(Setup)
  case edit(Edit)
  case clarify(String)

  enum Goal: String, Decodable {
    case fiveK = "5k"
    case tenK = "10k"
    case halfMarathon = "half_marathon"
    case marathon

    var distance: CoachRaceDistance {
      switch self {
      case .fiveK: .fiveK
      case .tenK: .tenK
      case .halfMarathon: .halfMarathon
      case .marathon: .marathon
      }
    }
  }

  struct Setup: Decodable, Equatable {
    let goal: Goal?
    let raceDate: String?
    let availableWeekdays: [Int]?
    let longRunWeekday: Int?
    let minutesPerRun: Int?
  }

  enum Action: String, Decodable {
    case move, shorten, easy = "switch_to_easy", rest, skip
  }

  struct Edit: Decodable, Equatable {
    let action: Action
    let target: CoachAISelector
    let moveTo: CoachAISelector?
    let durationMinutes: Int?
  }

  private enum Tag: String, Decodable {
    case create = "create_plan"
    case edit = "edit_plan"
    case clarify
  }
  private enum CodingKeys: String, CodingKey { case type, question }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    switch try container.decode(Tag.self, forKey: .type) {
    case .create:
      let value = try Setup(from: decoder)
      if let weekdays = value.availableWeekdays {
        guard !weekdays.isEmpty, Set(weekdays).count == weekdays.count,
          weekdays.allSatisfy({ (1...7).contains($0) })
        else { throw CoachAIError.invalidDraft }
      }
      if let weekday = value.longRunWeekday, !(1...7).contains(weekday) { throw CoachAIError.invalidDraft }
      if let minutes = value.minutesPerRun, !(1...300).contains(minutes) { throw CoachAIError.invalidDraft }
      self = .create(value)
    case .edit:
      let value = try Edit(from: decoder)
      guard (value.action == .move) == (value.moveTo != nil),
        (value.action == .shorten) == (value.durationMinutes != nil)
      else { throw CoachAIError.invalidDraft }
      if let minutes = value.durationMinutes, !(1...300).contains(minutes) { throw CoachAIError.invalidDraft }
      self = .edit(value)
    case .clarify:
      let question = try container.decode(String.self, forKey: .question)
      guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        question.utf16.count <= 300
      else { throw CoachAIError.invalidDraft }
      self = .clarify(question)
    }
  }
}

struct CoachAISelector: Decodable, Equatable {
  enum Relative: String, Decodable { case today, tomorrow, next }
  let date: String?
  let weekday: Int?
  let relative: Relative?

  private enum CodingKeys: String, CodingKey { case date, weekday, relative }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    date = try container.decodeIfPresent(String.self, forKey: .date)
    weekday = try container.decodeIfPresent(Int.self, forKey: .weekday)
    relative = try container.decodeIfPresent(Relative.self, forKey: .relative)
    guard [date != nil, weekday != nil, relative != nil].filter({ $0 }).count == 1 else {
      throw CoachAIError.invalidDraft
    }
    if let weekday, !(1...7).contains(weekday) { throw CoachAIError.invalidDraft }
  }

  func day(from now: Date, calendar: Calendar) -> Date? {
    let today = calendar.startOfDay(for: now)
    if let date { return Self.parseDate(date, calendar: calendar) }
    if let weekday {
      let offset = ((weekday % 7 + 1) - calendar.component(.weekday, from: today) + 7) % 7
      return calendar.date(byAdding: .day, value: offset, to: today)
    }
    switch relative {
    case .today: return today
    case .tomorrow: return calendar.date(byAdding: .day, value: 1, to: today)
    case .next, .none: return nil
    }
  }

  static func parseDate(_ value: String, calendar: Calendar) -> Date? {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3, parts.map(\.count) == [4, 2, 2],
      parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
      let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
      (1900...2299).contains(year), (1...12).contains(month), (1...31).contains(day)
    else { return nil }
    var gregorian = Calendar(identifier: .gregorian)
    gregorian.timeZone = calendar.timeZone
    let partsDate = DateComponents(year: year, month: month, day: day)
    guard let date = gregorian.date(from: partsDate) else { return nil }
    let measured = gregorian.dateComponents([.year, .month, .day], from: date)
    guard measured.year == year, measured.month == month, measured.day == day else { return nil }
    return gregorian.startOfDay(for: date)
  }
}

struct CoachAIPlanRevision: Equatable {
  let id: UUID?
  let revision: Int?

  init(_ plan: CoachPlan?) {
    id = plan?.id
    revision = plan?.revision
  }
}

enum CoachAIError: LocalizedError, Equatable {
  case unavailable, pendingDeletion, consentRequired, invalidDraft, stale, alreadyCompleted, quota
  case inProgress, requestEnded, sessionExpired, verificationFailed, guestSessionEnded

  private struct APIFailure: Decodable {
    struct Detail: Decodable { let code: String }
    let error: Detail
  }

  static func responseFailure(_ data: Data, status: Int) -> Self {
    let code = (try? JSONDecoder().decode(APIFailure.self, from: data))?.error.code
    return switch code {
    case "COACH_COMPLETED": .alreadyCompleted
    case "IN_PROGRESS": .inProgress
    case "COACH_REQUEST_ENDED", "REQUEST_CONFLICT", "INVALID_REQUEST": .requestEnded
    case "AUTH_EXPIRED": .sessionExpired
    case "APP_CHECK_INVALID": .verificationFailed
    case "AUTH_INVALID", "AUTH_REVOKED", "AUTH_DISABLED", "DATA_CLEARED": .guestSessionEnded
    case "CONSENT_REQUIRED": .consentRequired
    default: status == 429 ? .quota : .unavailable
    }
  }

  var errorDescription: String? {
    switch self {
    case .unavailable: coachAIText("error.unavailable")
    case .pendingDeletion: coachAIText("error.pendingDeletion")
    case .consentRequired: coachAIText("error.consentRequired")
    case .invalidDraft: coachAIText("error.invalidDraft")
    case .stale: coachAIText("error.stale")
    case .alreadyCompleted: coachAIText("error.alreadyCompleted")
    case .quota: coachAIText("error.quota")
    case .inProgress: coachAIText("error.inProgress")
    case .requestEnded: coachAIText("error.requestEnded")
    case .sessionExpired: coachAIText("error.sessionExpired")
    case .verificationFailed: coachAIText("error.verificationFailed")
    case .guestSessionEnded: coachAIText("error.guestSessionEnded")
    }
  }
}

func coachAIText(_ key: String) -> String {
  NSLocalizedString(key, tableName: "CoachAI", comment: "")
}
