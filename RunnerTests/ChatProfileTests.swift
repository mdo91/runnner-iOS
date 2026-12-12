import Foundation
import XCTest

@MainActor final class ChatProfileTests: XCTestCase {
  private func defaults() -> UserDefaults {
    let name = "runner.chat.profile.tests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
    return UserDefaults(suiteName: name)!
  }

  private func profile(
    age: Int = 35, height: Double = 174.3, weight: Double = 71.2
  ) -> RunnerChatProfile {
    RunnerChatProfile(ageYears: age, heightCm: height, weightKg: weight)
  }

  func testProfileRejectsInvalidAndNonfiniteMeasurements() throws {
    XCTAssertTrue(profile(age: 18, height: 100, weight: 30).isValid)
    XCTAssertTrue(profile(age: 120, height: 250, weight: 300).isValid)
    XCTAssertFalse(profile(age: 17).isValid)
    XCTAssertFalse(profile(age: 121).isValid)
    XCTAssertFalse(profile(height: 99.9).isValid)
    XCTAssertFalse(profile(height: .infinity).isValid)
    XCTAssertFalse(profile(weight: .nan).isValid)
    XCTAssertFalse(profile(weight: 300.1).isValid)
    var unknownUnit = profile()
    unknownUnit.heightUnit = "meters"
    XCTAssertFalse(unknownUnit.isValid)
    XCTAssertEqual(try JSONDecoder().decode(RunnerChatProfile.self,
      from: JSONEncoder().encode(profile())), profile())
  }

  func testLegacyProfileWithoutGenderStillDecodesAndDraftKeepsItUnspecified() throws {
    let legacy = Data(#"{"ageYears":35,"heightCm":174.3,"weightKg":71.2,"heightUnit":"cm","weightUnit":"kg"}"#.utf8)
    let decoded = try JSONDecoder().decode(RunnerChatProfile.self, from: legacy)
    XCTAssertNil(decoded.gender)
    XCTAssertTrue(decoded.isValid)
    XCTAssertNil(RunnerChatProfileDraft(profile: decoded).profile.gender)
    let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any])
    XCTAssertNil(encoded["gender"])
  }

  func testGenderRoundTripsAndDraftEditsDoNotChangeMeasurements() throws {
    for gender in RunnerChatGender.allCases {
      var original = profile()
      original.gender = gender
      XCTAssertTrue(original.isValid)
      XCTAssertEqual(try JSONDecoder().decode(RunnerChatProfile.self,
        from: JSONEncoder().encode(original)), original)
      var draft = RunnerChatProfileDraft(profile: original)
      draft.heightUnit = "ft"
      draft.weightUnit = "lb"
      XCTAssertEqual(draft.profile.gender, gender)
      XCTAssertEqual(draft.profile.heightCm, original.heightCm)
      XCTAssertEqual(draft.profile.weightKg, original.weightKg)
      draft.gender = nil
      XCTAssertNil(draft.profile.gender)
      XCTAssertTrue(draft.profile.isValid)
    }
  }

  func testLegacyConsentRequiresRenewalWithoutDiscardingSavedMeasurements() throws {
    let preferences = defaults()
    let legacy = Data(#"{"runner-a":{"profile":{"ageYears":35,"heightCm":174.3,"weightKg":71.2,"heightUnit":"cm","weightUnit":"kg"},"consentVersion":"openai-chat-2026-11-25"}}"#.utf8)
    preferences.set(legacy, forKey: "runnerChat.profileRecords.v1")
    let store = ChatProfileStore(defaults: preferences)
    store.bind(uid: "runner-a")
    XCTAssertEqual(store.profile, profile())
    XCTAssertNil(store.profile?.gender)
    XCTAssertFalse(store.isReady)
    store.acceptConsent()
    XCTAssertTrue(store.isReady)
  }

  func testGenderIsAccountScopedAndRestoresAcrossLaunches() {
    let preferences = defaults()
    let store = ChatProfileStore(defaults: preferences)
    var first = profile()
    first.gender = .nonBinary
    store.bind(uid: "runner-a")
    store.save(profile: first)
    store.acceptConsent()
    store.bind(uid: "runner-b")
    store.save(profile: profile(age: 45))
    XCTAssertNil(store.profile?.gender)
    let restored = ChatProfileStore(defaults: preferences)
    restored.bind(uid: "runner-a")
    XCTAssertEqual(restored.profile?.gender, .nonBinary)
    XCTAssertTrue(restored.isReady)
    restored.bind(uid: "runner-b")
    XCTAssertNil(restored.profile?.gender)
  }

  func testChangingUnitsNeverRoundsStoredMeasurementsEvenAtBounds() {
    for original in [profile(), profile(height: 100, weight: 30), profile(height: 250, weight: 300)] {
      var draft = RunnerChatProfileDraft(profile: original)
      for _ in 0..<100 {
        draft.heightUnit = "ft"
        draft.weightUnit = "lb"
        XCTAssertTrue(draft.inchValues.contains(draft.inchValue))
        XCTAssertTrue(RunnerChatProfileDraft.poundValues.contains(draft.poundValue))
        draft.heightUnit = "cm"
        draft.weightUnit = "kg"
      }
      XCTAssertEqual(draft.profile, original)
    }
  }

  func testImperialWheelCombinationsStayWithinCanonicalBounds() {
    var draft = RunnerChatProfileDraft(profile: profile())
    draft.heightUnit = "ft"
    draft.weightUnit = "lb"
    for feet in 3...8 {
      draft.setFeet(feet)
      let inches = draft.inchValues
      for inch in inches {
        draft.setInches(inch)
        XCTAssertTrue(draft.profile.isValid, "Invalid height at \(feet) feet \(inch) inches")
        XCTAssertEqual(draft.feetValue, feet)
        XCTAssertEqual(draft.inchValue, inch)
      }
    }
    draft.setPounds(67)
    XCTAssertTrue(draft.profile.isValid)
    draft.setPounds(661)
    XCTAssertTrue(draft.profile.isValid)
  }

  func testMetricDecimalWheelHandlesRoundingAndUpperBoundary() {
    var draft = RunnerChatProfileDraft(profile: profile(weight: 69.96))
    XCTAssertEqual(draft.kilogramValue, 70)
    XCTAssertEqual(draft.kilogramTenthsValue, 0)
    XCTAssertEqual(draft.profile.weightKg, 69.96)
    draft.setKilograms(300)
    draft.setKilogramTenths(9)
    XCTAssertEqual(draft.profile.weightKg, 300)
    XCTAssertEqual(draft.kilogramTenthsValues, 0...0)
    draft.setKilograms(30)
    draft.setKilogramTenths(7)
    XCTAssertEqual(draft.profile.weightKg, 30.7, accuracy: 0.000001)
  }

  func testProfileAndConsentAreAccountScopedAndRestoreAcrossLaunches() {
    let preferences = defaults()
    let store = ChatProfileStore(defaults: preferences)
    store.bind(uid: "runner-a")
    XCTAssertFalse(store.isReady)
    store.save(profile: profile())
    XCTAssertFalse(store.isReady)
    store.acceptConsent()
    XCTAssertTrue(store.isReady)
    store.bind(uid: "runner-a")
    XCTAssertTrue(store.isReady)

    store.bind(uid: "runner-b")
    XCTAssertNil(store.profile)
    XCTAssertNil(store.consentVersion)
    XCTAssertFalse(store.isReady)
    store.save(profile: profile(age: 45))
    store.bind(uid: nil)
    XCTAssertNil(store.profile)
    store.bind(uid: "runner-a")
    XCTAssertEqual(store.profile?.ageYears, 35)
    XCTAssertTrue(store.isReady)

    let relaunched = ChatProfileStore(defaults: preferences)
    relaunched.bind(uid: "runner-a")
    XCTAssertEqual(relaunched.profile, store.profile)
    XCTAssertTrue(relaunched.isReady)
    relaunched.bind(uid: "runner-b")
    XCTAssertEqual(relaunched.profile?.ageYears, 45)
    XCTAssertFalse(relaunched.isReady)
  }

  func testConsentNeedsValidProfileAndWithdrawalRetainsEditableProfile() {
    let store = ChatProfileStore(defaults: defaults())
    store.bind(uid: "runner-a")
    store.acceptConsent()
    XCTAssertNil(store.consentVersion)
    store.save(profile: profile(age: 17))
    XCTAssertNil(store.profile)
    store.save(profile: profile())
    store.acceptConsent()
    store.withdrawConsent()
    XCTAssertFalse(store.isReady)
    XCTAssertNotNil(store.profile)
    store.bind(uid: nil)
    store.bind(uid: "runner-a")
    XCTAssertFalse(store.isReady)
    XCTAssertNotNil(store.profile)
  }

  func testDeletionClearsOnlyItsOwnerAndLocalClearClearsEveryAccount() {
    let preferences = defaults()
    let store = ChatProfileStore(defaults: preferences)
    for uid in ["runner-a", "runner-b"] {
      store.bind(uid: uid)
      store.save(profile: profile())
      store.acceptConsent()
    }
    store.delete(uid: "runner-a")
    XCTAssertTrue(store.isReady)
    store.bind(uid: "runner-a")
    XCTAssertNil(store.profile)
    store.bind(uid: "runner-b")
    XCTAssertTrue(store.isReady)
    store.clearLocalData()
    XCTAssertFalse(store.isReady)
    XCTAssertNil(store.profile)
    let relaunched = ChatProfileStore(defaults: preferences)
    relaunched.bind(uid: "runner-b")
    XCTAssertNil(relaunched.profile)
  }
}
