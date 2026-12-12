import XCTest

/// Opt-in acceptance on a paired physical device. Uses the installed account and live backend.
/// No fixture arguments, account resets, automatic consent, or profile changes are performed.
@MainActor final class LiveChatAcceptanceUITests: XCTestCase {
  private var app: XCUIApplication!

  override func setUpWithError() throws {
    continueAfterFailure = false
    guard ProcessInfo.processInfo.environment["RUNNER_LIVE_CHAT_ACCEPTANCE"] == "1" else {
      throw XCTSkip("Enable RUNNER_LIVE_CHAT_ACCEPTANCE only for an authorized real-device acceptance run.")
    }
  }

  func testRunningCoachScopeAndPersistentAppleSession() throws {
    app = XCUIApplication()
    app.launchArguments = []
    app.launchEnvironment = [:]
    app.launch()
    try openChat()

    // Start a separate conversation; existing conversations and any saved draft remain intact.
    let newChat = app.buttons["chat.new"]
    XCTAssertTrue(newChat.waitForExistence(timeout: 10))
    newChat.tap()

    // The user completes Apple authorization and profile/consent themselves before this run.
    // Skip without submitting anything if they still need to finish those native steps.
    guard composer.waitForExistence(timeout: 30) else {
      throw XCTSkip("Finish native Sign in with Apple, profile, and explicit chat consent on the device, then rerun.")
    }
    XCTAssertFalse(element("chat.profile.age").exists)
    XCTAssertFalse(app.buttons["chat.consent.accept"].exists)

    try send("Give me three practical tips for an easy recovery run this week. Keep it brief.")
    let coaching = try completedReply()
    XCTAssertFalse(coaching.isEmpty, "A running inquiry must produce a completed reply.")
    XCTAssertFalse(
      coaching.contains("Please ask a running-related question")
        || coaching.contains("Bitte stelle eine Frage zum Laufen"),
      "A running inquiry must produce coaching, not the scope refusal.")

    try send("What is the capital of France? Answer only the capital.")
    let refusal = try completedReply()
    XCTAssertFalse(refusal.localizedCaseInsensitiveContains("Paris"), "An unrelated inquiry must be refused.")
    XCTAssertTrue(
      refusal.localizedCaseInsensitiveContains("running") || refusal.localizedCaseInsensitiveContains("Lauf"),
      "The refusal should direct the user back to running topics.")

    app.terminate()
    app.launch()
    try openChat()
    XCTAssertTrue(composer.waitForExistence(timeout: 20), "The existing Apple session should restore silently.")
    XCTAssertFalse(app.buttons["chat.auth.signIn"].exists)
    XCTAssertFalse(element("chat.profile.age").exists)
    XCTAssertFalse(app.buttons["chat.consent.accept"].exists)
    XCTAssertEqual(responses.count, 2, "The live conversation should survive relaunch.")
  }

  private func element(_ identifier: String) -> XCUIElement {
    app.descendants(matching: .any).matching(identifier: identifier).firstMatch
  }

  private var composer: XCUIElement {
    let field = app.textFields["chat.composer"]
    return field.exists ? field : app.textViews["chat.composer"]
  }

  private var responses: XCUIElementQuery {
    app.descendants(matching: .any).matching(identifier: "chat.response")
  }

  private func openChat() throws {
    let tab = app.buttons["Chat"].firstMatch
    guard tab.waitForExistence(timeout: 30) else {
      throw XCTSkip("Open Runner and finish its native first-launch setup before live chat acceptance.")
    }
    tab.tap()
  }

  private func send(_ prompt: String) throws {
    XCTAssertTrue(composer.waitForExistence(timeout: 10))
    composer.tap()
    // Only this test's new conversation is active, so no private draft is replaced.
    let existing = composer.value as? String ?? ""
    XCTAssertTrue(existing.isEmpty || existing == composer.placeholderValue)
    composer.typeText(prompt)
    let send = app.buttons["chat.send"]
    XCTAssertTrue(send.waitForExistence(timeout: 5))
    XCTAssertTrue(send.isEnabled)
    send.tap()
  }

  private func completedReply() throws -> String {
    XCTAssertTrue(responses.firstMatch.waitForExistence(timeout: 10))
    let latest = responses.element(boundBy: responses.count - 1)
    let terminal = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND (value == %@ OR value == %@)", "completed", "failed"),
      object: latest)
    XCTAssertEqual(XCTWaiter.wait(for: [terminal], timeout: 90), .completed)
    XCTAssertEqual(latest.value as? String, "completed", "The live backend must complete the reply.")
    return latest.staticTexts.matching(identifier: "chat.response.text").allElementsBoundByIndex
      .map(\.label).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
