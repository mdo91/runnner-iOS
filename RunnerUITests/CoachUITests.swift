import XCTest

@MainActor final class CoachUITests: XCTestCase {
  private let fixtureID = UUID().uuidString

  func testManualPlanCanStartAndReopenWithoutAnAccountOrHealthData() {
    continueAfterFailure = false
    let app = XCUIApplication()
    app.launchArguments = ["--ui-scenario", "coach-empty", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    app.launchEnvironment = ["RUNNER_TEST_ID": fixtureID]
    app.launch()
    let coach = app.tabBars.buttons["Coach"]
    XCTAssertTrue(coach.waitForExistence(timeout: 15))
    coach.tap()
    let create = app.buttons["coach.create"]
    XCTAssertTrue(create.waitForExistence(timeout: 5))
    create.tap()
    enter("3", in: "coach.baseline.runs", app: app)
    enter("90", in: "coach.baseline.minutes", app: app)
    enter("40", in: "coach.baseline.longest", app: app)
    let confirm = app.switches["coach.baseline.confirm"]
    reveal(confirm, in: app)
    confirm.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    XCTAssertEqual(confirm.value as? String, "1")
    let preview = app.buttons["coach.preview"]
    reveal(preview, in: app)
    XCTAssertTrue(preview.isEnabled)
    preview.tap()
    let activate = app.buttons["coach.activate"]
    XCTAssertTrue(activate.waitForExistence(timeout: 5), app.debugDescription)
    activate.tap()
    let nextWorkout = app.staticTexts["Next workout"]
    XCTAssertTrue(nextWorkout.waitForExistence(timeout: 5))
    app.terminate()
    app.launch()
    XCTAssertTrue(coach.waitForExistence(timeout: 10))
    coach.tap()
    XCTAssertTrue(nextWorkout.waitForExistence(timeout: 5))
  }

  private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
    for _ in 0..<7 {
      if element.exists && element.isHittable { return }
      app.swipeUp()
    }
    XCTAssertTrue(element.isHittable)
  }

  private func enter(_ text: String, in identifier: String, app: XCUIApplication) {
    let field = app.textFields[identifier]
    reveal(field, in: app)
    field.tap()
    if let value = field.value as? String, value != field.placeholderValue {
      field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
    }
    field.typeText(text)
  }
}
