import XCTest

@MainActor final class CoachUITests: XCTestCase {
  private func openFreePlanSetup(selecting goal: String? = nil) -> XCUIApplication {
    continueAfterFailure = false
    let app = XCUIApplication()
    // Exercise the shipped Coach configuration without a Coach-specific launch override.
    app.launchArguments = ["--ui-scenario", "empty", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
    app.launchEnvironment = ["RUNNER_TEST_ID": UUID().uuidString, "RUNNER_PRO_FIXTURE": "free"]
    app.launch()
    let coach = app.buttons["Coach"].firstMatch
    XCTAssertTrue(coach.waitForExistence(timeout: 15))
    coach.tap()
    let create = app.buttons["coach.create"]
    XCTAssertTrue(create.waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["coach.ai.entry"].exists)
    if let goal {
      for distance in ["fiveK", "tenK", "halfMarathon", "marathon"] {
        XCTAssertTrue(app.buttons["coach.goal.\(distance)"].exists, distance)
      }
      let choice = app.buttons["coach.goal.\(goal)"]
      choice.tap()
      XCTAssertTrue(choice.isSelected)
      let capture = XCTAttachment(screenshot: app.screenshot())
      capture.name = "Free Coach"
      capture.lifetime = .keepAlways
      add(capture)
    }
    create.tap()
    return app
  }

  func testFreeCoachOffersAllFourRaceDistances() {
    let app = openFreePlanSetup(selecting: "marathon")
    let picker = app.descendants(matching: .any).matching(identifier: "coach.distance").firstMatch
    XCTAssertTrue(picker.waitForExistence(timeout: 8))
    let setup = XCTAttachment(screenshot: app.screenshot())
    setup.name = "Marathon setup"
    setup.lifetime = .keepAlways
    add(setup)
    picker.tap()
    for distance in ["5K", "10K", "Half marathon", "Marathon"] {
      let option = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", distance)).firstMatch
      XCTAssertTrue(option.waitForExistence(timeout: 5), distance)
    }
    XCTAssertFalse(app.buttons["pro.subscribe"].exists)
  }

  func testManualPlanCanStartAndReopenWithoutAnAccountOrHealthData() {
    let app = openFreePlanSetup()
    enter("3", in: "coach.baseline.runs", app: app)
    enter("90", in: "coach.baseline.minutes", app: app)
    enter("40", in: "coach.baseline.longest", app: app)
    let done = app.buttons["coach.keyboardDone"].firstMatch
    if done.isHittable { done.tap() }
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
    let coach = app.buttons["Coach"].firstMatch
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
