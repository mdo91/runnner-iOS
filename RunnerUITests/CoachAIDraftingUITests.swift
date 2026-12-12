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
    tap(app.switches["coach.ai.adult"], in: app)
    XCTAssertFalse(send.isEnabled)
    tap(app.switches["coach.ai.allow"], in: app)
    tap(send, in: app)

    let setup = app.buttons["coach.ai.reviewSetup"]
    XCTAssertTrue(setup.waitForExistence(timeout: 10))
    tap(setup, in: app)
    XCTAssertTrue(app.textFields["coach.baseline.runs"].exists)
    XCTAssertFalse(app.staticTexts["Today and upcoming"].exists)
  }

  private func tap(_ element: XCUIElement, in app: XCUIApplication) {
    for _ in 0..<7 {
      if element.exists && element.isHittable {
        element.tap()
        return
      }
      app.swipeUp()
    }
    XCTFail("Control was unavailable")
  }
}
