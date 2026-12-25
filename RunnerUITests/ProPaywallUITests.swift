import UIKit
import XCTest

@MainActor final class ProPaywallUITests: XCTestCase {
  private var app: XCUIApplication!
  private let testID = UUID().uuidString

  override func setUpWithError() throws { continueAfterFailure = false }
  override func tearDownWithError() throws { app?.terminate() }

  private func launch(_ scenario: String = "populated", language: String = "en",
                      plan: String = "free", large: Bool = false) {
    app = XCUIApplication()
    app.launchArguments = ["--ui-scenario", scenario, "-AppleLanguages", "(\(language))",
                           "-AppleLocale", language == "de" ? "de_DE" : "en_US"]
    app.launchEnvironment = ["RUNNER_TEST_ID": testID, "RUNNER_PRO_FIXTURE": plan,
                             "RUNNER_LARGE_TEXT": large ? "1" : "0",
                             "RUNNER_CHAT_SETUP_FIXTURE": "1"]
    app.launch()
  }

  private func tap(_ identifier: String) {
    let element = app.buttons[identifier].firstMatch
    XCTAssertTrue(element.waitForExistence(timeout: 15), identifier)
    element.tap()
  }

  private func capture(_ name: String) {
    // Wait for the button highlight and sheet transition to finish before capturing.
    Thread.sleep(forTimeInterval: 0.6)
    let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    image.name = name
    image.lifetime = .keepAlways
    add(image)
  }

  func testCloseWelcomeOfferAndResumeChatAfterPurchase() {
    launch("onboarding")
    tap("onboarding.skip")
    tap("pro.close")
    tap("History")
    tap("Chat")
    XCTAssertTrue(app.buttons["pro.subscribe"].waitForExistence(timeout: 8))
    XCTAssertEqual(app.buttons["pro.subscribe"].label, "Start 7-day free trial")
    XCTAssertFalse(app.buttons["chat.send"].exists)
    capture("Annual")
    tap("pro.monthly")
    XCTAssertEqual(app.buttons["pro.subscribe"].label, "Subscribe")
    XCTAssertTrue(app.staticTexts["pro.terms"].label.contains("$5.99"))
    capture("Monthly")
    tap("pro.close")
    XCTAssertTrue(app.buttons["pro.close"].waitForNonExistence(timeout: 5))
    capture("Dismissed")
    XCTAssertTrue(app.navigationBars["History"].waitForExistence(timeout: 5))
    tap("Chat")
    tap("pro.subscribe")
    let profile = app.descendants(matching: .any).matching(identifier: "chat.profile.age").firstMatch
    XCTAssertTrue(profile.waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["pro.subscribe"].exists)
  }

  private func assertTabOrder(_ labels: [String]) {
    let buttons = labels.map { app.buttons[$0].firstMatch }
    for button in buttons { XCTAssertTrue(button.waitForExistence(timeout: 8)) }
    for (left, right) in zip(buttons, buttons.dropFirst()) {
      XCTAssertLessThan(left.frame.midX, right.frame.midX, "\(left.label) must precede \(right.label)")
    }
  }

  func testFreePlansAndCenteredProChat() {
    launch("empty")
    // iPad may expose top tabs as buttons outside an accessibility tab bar.
    let plans = app.buttons["Plans"].firstMatch
    let chat = app.buttons["Chat"].firstMatch
    XCTAssertTrue(plans.waitForExistence(timeout: 15))
    assertTabOrder(["Latest", "History", "Chat", "Activity", "Plans"])
    plans.tap()
    XCTAssertTrue(app.navigationBars["Plans"].waitForExistence(timeout: 5))
    capture("Plans and centered Chat")
    XCTAssertTrue(app.buttons["coach.create"].waitForExistence(timeout: 8))
    XCTAssertFalse(app.buttons["pro.subscribe"].exists)
    chat.tap()
    XCTAssertTrue(app.buttons["pro.subscribe"].waitForExistence(timeout: 8))
    XCTAssertFalse(app.buttons["chat.send"].exists)
    tap("pro.close")
    XCTAssertTrue(app.buttons["pro.close"].waitForNonExistence(timeout: 5))
    XCTAssertTrue(app.buttons["coach.create"].waitForExistence(timeout: 8))
    XCTAssertTrue(app.buttons["coach.create"].isHittable)
    chat.tap()
    tap("pro.subscribe")
    let profile = app.descendants(matching: .any).matching(identifier: "chat.profile.age").firstMatch
    XCTAssertTrue(profile.waitForExistence(timeout: 10))
    XCTAssertFalse(app.buttons["pro.subscribe"].exists)
  }

  func testGermanSubscriberAndTrialEligibility() {
    launch(language: "de", plan: "expired")
    assertTabOrder(["Aktuell", "Verlauf", "Chat", "Aktivität", "Pläne"])
    tap("Chat")
    XCTAssertTrue(app.buttons["pro.subscribe"].waitForExistence(timeout: 8))
    XCTAssertEqual(app.buttons["pro.subscribe"].label, "Abonnieren")
    capture("German")
    tap("pro.restore")
    XCTAssertTrue(app.staticTexts["pro.notice"].waitForExistence(timeout: 5))
    tap("pro.close")
  }

  func testFreeChatAtAccessibilitySize() {
    launch(large: true)
    tap("Chat")
    XCTAssertTrue(app.buttons["pro.close"].waitForExistence(timeout: 8))
    let subscribe = app.buttons["pro.subscribe"]
    for _ in 0..<8 where !subscribe.isHittable { app.swipeUp() }
    XCTAssertTrue(subscribe.isHittable)
    tap("pro.close")
  }
}
