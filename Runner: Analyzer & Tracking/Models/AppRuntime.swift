import Foundation
import SwiftUI

/// Fixture configuration is available only in Debug; features select their own service implementations.
enum AppRuntime {
  static var scenario: String? {
    #if DEBUG
      // Isolate the app host: the test's own StoreKit session must run before
      // the first receipt lookup, without starting Health or cloud services.
      if ProcessInfo.processInfo.environment["XCTestBundlePath"]?.hasSuffix("RunnerStoreKitTests.xctest") == true {
        return "populated"
      }
      let arguments = ProcessInfo.processInfo.arguments
      if let index = arguments.firstIndex(of: "--ui-scenario"), arguments.count > index + 1 {
        return arguments[index + 1]
      }
      if arguments.contains("--runner-fixtures") { return "populated" }
    #endif
    return nil
  }
  static var isFixture: Bool { scenario != nil }
  static var coachEnabled: Bool {
    if scenario?.hasPrefix("coach") == true { return true }
    #if DEBUG
      if ProcessInfo.processInfo.environment["RUNNER_COACH_ENABLED"] == "1" { return true }
    #endif
    guard let url = Bundle.main.url(forResource: "ServiceConfig", withExtension: "plist"),
      let data = try? Data(contentsOf: url),
      let config = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    else { return false }
    return config["COACH_ENABLED"] as? Bool == true
  }
  /// Native photo tools can be checked in a disposable simulator while Health/cloud stay isolated.
  static var useFixturePhotos: Bool {
    #if DEBUG
      return isFixture && ProcessInfo.processInfo.environment["RUNNER_NATIVE_PHOTOS"] != "1"
    #else
      return false
    #endif
  }
  static var now: Date {
    isFixture ? Date(timeIntervalSince1970: 1_791_540_000) : Date()
  }
  static var calendar: Calendar {
    var result = Calendar.current
    if isFixture {
      result = Calendar(identifier: .gregorian)
      result.timeZone = TimeZone(identifier: "Europe/Istanbul")!
      result.firstWeekday = 2
      result.minimumDaysInFirstWeek = 4
    }
    return result
  }
  static let defaults: UserDefaults = {
    guard isFixture else { return .standard }
    let raw = ProcessInfo.processInfo.environment["RUNNER_TEST_ID"] ?? "preview"
    let identifier = String(raw.filter { $0.isLetter || $0.isNumber || $0 == "-" }.prefix(64))
    return UserDefaults(suiteName: "com.runner.uitests.\(identifier)")!
  }()
  static var appearance: ColorScheme? {
    guard isFixture else { return nil }
    switch ProcessInfo.processInfo.environment["RUNNER_APPEARANCE"] {
    case "light": return .light
    case "dark": return .dark
    default: return nil
    }
  }
  static var largeText: Bool {
    isFixture && ProcessInfo.processInfo.environment["RUNNER_LARGE_TEXT"] == "1"
  }
}
