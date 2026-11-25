import UIKit
import XCTest

/// Exercises the chat as a user would, with fixture workouts and an isolated local store.
@MainActor final class ChatUITests: XCTestCase {
  private var app: XCUIApplication!
  private let testID = UUID().uuidString

  override func setUpWithError() throws { continueAfterFailure = false }

  override func tearDownWithError() throws {
    if let app {
      let screenshot = XCUIScreen.main.screenshot()
      let attachment = XCTAttachment(screenshot: screenshot)
      attachment.name = name
      attachment.lifetime = .keepAlways
      add(attachment)
      try? screenshot.pngRepresentation.write(to: evidenceURL("png"))
      try? app.debugDescription.write(to: evidenceURL("txt"), atomically: true, encoding: .utf8)
      app.terminate()
    }
    XCUIDevice.shared.orientation = .portrait
  }

  private func evidenceURL(_ suffix: String) -> URL {
    let directory = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["RUNNER_EVIDENCE_DIR"]
        ?? "/tmp/runner-ui-results/direct-screenshots", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let filename = String(name.map { $0.isLetter || $0.isNumber ? $0 : "_" })
    return directory.appendingPathComponent("\(filename).\(testID).\(suffix)")
  }

  private func launch(
    scenario: String = "populated", chatScenario: String = "normal",
    language: String = "en", largeText: Bool = false, reduceMotion: Bool = false
  ) {
    app = XCUIApplication()
    app.launchArguments = [
      "--ui-scenario", scenario, "-AppleLanguages", "(\(language))",
      "-AppleLocale", language == "de" ? "de_DE" : "en_US",
    ]
    app.launchEnvironment = [
      "RUNNER_TEST_ID": testID, "RUNNER_APPEARANCE": "dark",
      "RUNNER_LARGE_TEXT": largeText ? "1" : "0",
      "RUNNER_CHAT_SCENARIO": chatScenario,
      "RUNNER_CHAT_REDUCE_MOTION": reduceMotion ? "1" : "0",
    ]
    app.launch()
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND value == %@", "Fixtures ready"),
      object: app.buttons["navigation.settings"])
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
    let chat = app.buttons["Chat"].firstMatch
    XCTAssertTrue(chat.waitForExistence(timeout: 5))
    chat.tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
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

  private var userMessages: XCUIElementQuery {
    app.descendants(matching: .any).matching(identifier: "chat.message.user")
  }

  private var latestResponse: XCUIElement {
    responses.element(boundBy: max(0, responses.count - 1))
  }

  private func replaceDraft(with text: String) {
    composer.tap()
    let value = composer.value as? String ?? ""
    let old = value == composer.placeholderValue ? "" : value
    if !old.isEmpty {
      composer.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
    }
    if !text.isEmpty { composer.typeText(text) }
  }

  private func choosePrompt(_ intent: String) -> String {
    let pill = app.buttons["chat.prompt.\(intent)"].firstMatch
    let suggestions = app.scrollViews["chat.prompts"].firstMatch
    XCTAssertTrue(suggestions.waitForExistence(timeout: 5))
    XCTAssertTrue(pill.waitForExistence(timeout: 5))
    // Offscreen SwiftUI buttons can throw while XCTest computes isHittable.
    // Move the chip into the viewport using its frame before resolving a tap point.
    for _ in 0..<8 {
      let viewport = suggestions.frame.intersection(app.windows.firstMatch.frame)
        .insetBy(dx: 8, dy: 0)
      let frame = pill.frame
      let visible = frame.intersection(viewport)
      if !visible.isNull && visible.width >= min(frame.width, viewport.width) * 0.7
        && visible.height >= min(frame.height, viewport.height) * 0.7
      { break }
      if frame.midX > viewport.midX { suggestions.swipeLeft() }
      else { suggestions.swipeRight() }
    }
    let viewport = suggestions.frame.intersection(app.windows.firstMatch.frame)
      .insetBy(dx: 8, dy: 0)
    let visible = pill.frame.intersection(viewport)
    guard !visible.isNull, visible.width >= 24, visible.height >= 24 else {
      XCTFail("The suggested question did not scroll into view: \(intent)")
      return ""
    }
    let title = pill.label
    // The visible intersection remains tappable even when a large-text chip is
    // wider than the viewport and its default activation point is offscreen.
    suggestions.coordinate(withNormalizedOffset: .zero).withOffset(
      CGVector(dx: visible.midX - suggestions.frame.minX,
        dy: visible.midY - suggestions.frame.minY)).tap()
    XCTAssertTrue((composer.value as? String ?? "").contains(title))
    return title
  }

  @discardableResult private func waitForReply(_ status: String = "completed") -> XCUIElement {
    XCTAssertTrue(responses.firstMatch.waitForExistence(timeout: 5))
    let response = latestResponse
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND value == %@", status), object: response)
    XCTAssertEqual(
      XCTWaiter.wait(for: [ready], timeout: 40), .completed,
      "The latest response did not reach \(status)")
    return response
  }

  private func responseText(_ response: XCUIElement) -> String {
    ([response.label] + response.staticTexts.allElementsBoundByIndex.map(\.label))
      .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func newChat() {
    app.buttons["chat.new"].tap()
    XCTAssertTrue(element("chat.empty.title").waitForExistence(timeout: 5))
  }

  func testSuggestedPromptsAreEditableAndProduceDistinctReplies() {
    launch()
    var texts = Set<String>()
    for (index, intent) in ["performance", "improvements", "takeaways", "pace"].enumerated() {
      if index > 0 { newChat() }
      _ = choosePrompt(intent)
      XCTAssertEqual(userMessages.count, 0, "Selecting a suggestion must not send it")
      XCTAssertEqual(responses.count, 0)
      app.buttons["chat.send"].tap()
      let response = waitForReply()
      let text = responseText(response)
      XCTAssertFalse(text.isEmpty)
      texts.insert(text)
      XCTAssertEqual(userMessages.count, 1)
    }
    XCTAssertEqual(texts.count, 4, "Each suggested topic should have its own useful reply")
  }

  func testBlankMessagesAreDisabledAndEditedPromptIsSent() {
    launch()
    XCTAssertFalse(app.buttons["chat.send"].isEnabled)
    replaceDraft(with: "   ")
    XCTAssertFalse(app.buttons["chat.send"].isEnabled)
    replaceDraft(with: "")
    let title = choosePrompt("performance")
    composer.typeText(" Please focus on pacing")
    XCTAssertEqual(userMessages.count, 0)
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    XCTAssertTrue(userMessages.firstMatch.label.contains(title))
    XCTAssertTrue(userMessages.firstMatch.label.lowercased().contains("please focus on pacing"))
  }

  func testSavedConversationsRestoreTheirMessagesAndDrafts() {
    launch()
    let firstTitle = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    let firstReply = responseText(waitForReply())
    replaceDraft(with: "How could I keep a steadier pace?")
    newChat()
    _ = choosePrompt("takeaways")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    app.buttons["chat.history"].tap()
    let rows = app.buttons.matching(identifier: "chat.history.row")
    XCTAssertEqual(rows.count, 2)
    let first = rows.matching(NSPredicate(format: "label CONTAINS %@", firstTitle)).firstMatch
    XCTAssertTrue(first.waitForExistence(timeout: 5))
    first.tap()
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
    XCTAssertEqual(composer.value as? String, "How could I keep a steadier pace?")
    XCTAssertEqual(userMessages.count, 1)
    XCTAssertEqual(responseText(waitForReply()), firstReply)
  }

  func testDeletingConversationRemovesItsMessages() {
    launch()
    _ = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    app.buttons["chat.history"].tap()
    XCTAssertTrue(app.buttons["chat.history.row"].firstMatch.waitForExistence(timeout: 5))
    app.buttons["chat.history.delete"].firstMatch.tap()
    XCTAssertTrue(app.buttons["chat.history.confirmDelete"].firstMatch.waitForExistence(timeout: 5))
    app.buttons["chat.history.confirmDelete"].firstMatch.tap()
    XCTAssertTrue(app.buttons["chat.history.row"].firstMatch.waitForNonExistence(timeout: 5))
    app.buttons["chat.history.done"].tap()
    XCTAssertTrue(element("chat.empty.title").waitForExistence(timeout: 5))
    XCTAssertEqual(userMessages.count, 0)
    XCTAssertEqual(responses.count, 0)
  }

  func testEmptyHistoryClearlyUsesSampleRunData() {
    launch(scenario: "empty")
    let context = element("chat.context")
    XCTAssertTrue(context.waitForExistence(timeout: 5))
    let labels = ([context.label] + context.staticTexts.allElementsBoundByIndex.map(\.label))
      .joined(separator: " ").lowercased()
    XCTAssertTrue(labels.contains("sample"), "The absence of Health runs must be labeled as sample data")
    _ = choosePrompt("takeaways")
    app.buttons["chat.send"].tap()
    XCTAssertFalse(responseText(waitForReply()).isEmpty)
  }

  func testStopAndRetryKeepOneUserTurn() {
    launch(chatScenario: "slow")
    _ = choosePrompt("improvements")
    app.buttons["chat.send"].tap()
    XCTAssertTrue(element("chat.preparing").waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["chat.stop"].isEnabled)
    app.buttons["chat.stop"].tap()
    _ = waitForReply("stopped")
    XCTAssertEqual(userMessages.count, 1)
    XCTAssertTrue(app.buttons["chat.retry"].waitForExistence(timeout: 5))
    app.buttons["chat.retry"].tap()
    _ = waitForReply()
    XCTAssertEqual(userMessages.count, 1)
    XCTAssertEqual(responses.count, 1)
  }

  func testFailedReplyCanRetryWithoutDuplicatingQuestion() {
    launch(chatScenario: "failure")
    _ = choosePrompt("pace")
    app.buttons["chat.send"].tap()
    _ = waitForReply("failed")
    XCTAssertTrue(app.buttons["chat.retry"].waitForExistence(timeout: 5))
    app.buttons["chat.retry"].tap()
    XCTAssertFalse(responseText(waitForReply()).isEmpty)
    XCTAssertEqual(userMessages.count, 1)
    XCTAssertEqual(responses.count, 1)
  }

  func testGermanLargeTextAndReducedMotionRemainUsable() throws {
    launch(language: "de", largeText: true, reduceMotion: true)
    XCTAssertTrue(app.buttons["chat.history"].isHittable)
    XCTAssertTrue(app.buttons["chat.new"].isHittable)
    try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription])
    _ = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    XCTAssertFalse(responseText(waitForReply()).isEmpty)
    app.buttons["chat.history"].tap()
    XCTAssertTrue(app.buttons["chat.history.row"].firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(app.buttons["chat.history.done"].isHittable)
    app.buttons["chat.history.done"].tap()
    XCTAssertTrue(composer.waitForExistence(timeout: 5))
  }

  func testScrollBackOffersJumpToLatest() {
    launch()
    for intent in ["performance", "improvements", "takeaways"] {
      _ = choosePrompt(intent)
      app.buttons["chat.send"].tap()
      _ = waitForReply()
    }
    let transcript = app.scrollViews["chat.transcript"]
    XCTAssertTrue(transcript.waitForExistence(timeout: 5))
    transcript.swipeDown()
    transcript.swipeDown()
    let jump = app.buttons["chat.jumpLatest"]
    XCTAssertTrue(jump.waitForExistence(timeout: 5))
    jump.tap()
    XCTAssertTrue(jump.waitForNonExistence(timeout: 5))
    XCTAssertTrue(latestResponse.isHittable)
  }
}
