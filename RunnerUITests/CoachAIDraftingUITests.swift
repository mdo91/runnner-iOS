import XCTest

@MainActor final class CoachAIDraftingUITests: XCTestCase {
  func testGuestReviewsExactTextAndDraftWithoutActivatingAPlan() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-scenario", "coach-ai-empty", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    app.launchEnvironment = ["RUNNER_TEST_ID": UUID().uuidString]
    app.launch()

    let coach = app.tabBars.buttons["Coach"]
    XCTAssertTrue(coach.waitForExistence(timeout: 15))
    coach.tap()
    app.buttons["coach.ai.entry"].tap()
    let editor = app.textViews["coach.ai.message"]
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    editor.tap()
    editor.typeText("Draft a 10K plan.")
    tap(app.buttons["coach.ai.review"], in: app)

    let exact = app.staticTexts["coach.ai.disclosureText"]
    XCTAssertTrue(exact.waitForExistence(timeout: 5))
    XCTAssertEqual(exact.label, "Draft a 10K plan.")
    let send = app.buttons["coach.ai.send"]
    XCTAssertFalse(send.isEnabled)
    turnOn(app.switches["coach.ai.adult"], in: app)
    XCTAssertFalse(send.isEnabled)
    turnOn(app.switches["coach.ai.allow"], in: app)
    XCTAssertTrue(send.isEnabled, app.debugDescription)
    tap(send, in: app)
    XCTAssertTrue(editor.waitForExistence(timeout: 5), app.debugDescription)

    let setup = app.buttons["coach.ai.reviewSetup"]
    XCTAssertTrue(setup.waitForExistence(timeout: 10), app.debugDescription)
    tap(setup, in: app)
    XCTAssertTrue(app.textFields["coach.baseline.runs"].exists)
    XCTAssertFalse(app.staticTexts["Today and upcoming"].exists)
  }

  private func turnOn(_ element: XCUIElement, in app: XCUIApplication) {
    reveal(element, in: app)
    // A SwiftUI toggle's accessible frame can include its label. Tap the switch itself.
    let native = element.switches.firstMatch
    if native.exists && native.isHittable { native.tap() }
    if element.value as? String != "1" {
      element.coordinate(withNormalizedOffset: CGVector(dx: 0.90, dy: 0.5)).tap()
    }
    XCTAssertEqual(element.value as? String, "1", app.debugDescription)
  }

  private func tap(_ element: XCUIElement, in app: XCUIApplication) {
    reveal(element, in: app)
    element.tap()
  }

  private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
    for _ in 0..<7 {
      if element.exists && element.isHittable {
        return
      }
      app.swipeUp()
    }
    XCTFail("Control was unavailable")
  }
}
