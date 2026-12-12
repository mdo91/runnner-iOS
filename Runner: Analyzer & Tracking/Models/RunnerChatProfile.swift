import Foundation

/// Optional identity information entered by the runner, never inferred from Health data.
enum RunnerChatGender: String, Codable, CaseIterable, Sendable {
  case female, male, nonBinary, preferNotToSay
}

/// Self-reported profile; measurements are normalized independently of presentation units.
struct RunnerChatProfile: Codable, Equatable, Sendable {
  var ageYears: Int
  var heightCm: Double
  var weightKg: Double
  var heightUnit: String = "cm"
  var weightUnit: String = "kg"
  var gender: RunnerChatGender? = nil

  static let currentConsentVersion = "openai-chat-2026-11-26"
  static let ageBounds = 18...120
  static let heightBounds = 100.0...250.0
  static let weightBounds = 30.0...300.0
  static let centimetersPerInch = 2.54
  static let poundsPerKilogram = 2.2046226218487757

  var isValid: Bool {
    Self.ageBounds.contains(ageYears)
      && heightCm.isFinite && Self.heightBounds.contains(heightCm)
      && weightKg.isFinite && Self.weightBounds.contains(weightKg)
      && ["cm", "ft"].contains(heightUnit) && ["kg", "lb"].contains(weightUnit)
  }
}

/// A picker projection never changes a measurement until its wheel is edited.
/// This prevents repeated unit changes from rounding a runner's saved values.
struct RunnerChatProfileDraft: Equatable, Sendable {
  var ageYears: Int
  private(set) var heightCm: Double
  private(set) var weightKg: Double
  var heightUnit: String
  var weightUnit: String
  var gender: RunnerChatGender?

  init(profile: RunnerChatProfile) {
    ageYears = profile.ageYears
    heightCm = profile.heightCm
    weightKg = profile.weightKg
    heightUnit = profile.heightUnit
    weightUnit = profile.weightUnit
    gender = profile.gender
  }

  var profile: RunnerChatProfile {
    RunnerChatProfile(
      ageYears: ageYears, heightCm: heightCm, weightKg: weightKg,
      heightUnit: heightUnit, weightUnit: weightUnit, gender: gender)
  }

  static let centimeterValues = 100...250
  static let totalInchValues = 40...98
  static let kilogramValues = 30...300
  static let poundValues = 67...661

  var centimeterValue: Int { Int(heightCm.rounded()).clamped(to: Self.centimeterValues) }
  var totalInchValue: Int {
    Int((heightCm / RunnerChatProfile.centimetersPerInch).rounded()).clamped(to: Self.totalInchValues)
  }
  var feetValue: Int { totalInchValue / 12 }
  var inchValue: Int { totalInchValue % 12 }
  private var roundedKilogramTenths: Int {
    Int((weightKg * 10).rounded()).clamped(to: 300...3000)
  }
  var kilogramValue: Int { roundedKilogramTenths / 10 }
  var kilogramTenthsValue: Int { roundedKilogramTenths % 10 }
  var poundValue: Int {
    Int((weightKg * RunnerChatProfile.poundsPerKilogram).rounded()).clamped(to: Self.poundValues)
  }
  var kilogramTenthsValues: ClosedRange<Int> { kilogramValue == 300 ? 0...0 : 0...9 }
  var inchValues: ClosedRange<Int> {
    let lower = max(0, Self.totalInchValues.lowerBound - feetValue * 12)
    let upper = min(11, Self.totalInchValues.upperBound - feetValue * 12)
    return lower...upper
  }

  mutating func setCentimeters(_ value: Int) {
    heightCm = Double(value.clamped(to: Self.centimeterValues))
  }
  mutating func setFeet(_ value: Int) {
    let feet = value.clamped(to: 3...8)
    let inches = (feet * 12 + inchValue).clamped(to: Self.totalInchValues)
    heightCm = Double(inches) * RunnerChatProfile.centimetersPerInch
  }
  mutating func setInches(_ value: Int) {
    let inches = (feetValue * 12 + value).clamped(to: Self.totalInchValues)
    heightCm = Double(inches) * RunnerChatProfile.centimetersPerInch
  }
  mutating func setKilograms(_ value: Int) {
    let decimal = Double(kilogramTenthsValue) / 10
    weightKg = min(300, Double(value.clamped(to: Self.kilogramValues)) + decimal)
  }
  mutating func setKilogramTenths(_ value: Int) {
    weightKg = Double(kilogramValue) + Double(value.clamped(to: kilogramTenthsValues)) / 10
  }
  mutating func setPounds(_ value: Int) {
    weightKg = Double(value.clamped(to: Self.poundValues)) / RunnerChatProfile.poundsPerKilogram
  }
}

private extension Int {
  func clamped(to range: ClosedRange<Int>) -> Int { Swift.min(range.upperBound, Swift.max(range.lowerBound, self)) }
}
