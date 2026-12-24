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
    language: String = "en", largeText: Bool = false, reduceMotion: Bool = false,
    setupFixture: Bool = false, expectProfile: Bool = false, units: String = "metric"
  ) {
    app = XCUIApplication()
    app.launchArguments = [
      "--ui-scenario", scenario, "-AppleLanguages", "(\(language))",
      "-AppleLocale", language == "de" ? "de_DE" : "en_US", "-units", units,
    ]
    app.launchEnvironment = [
      "RUNNER_TEST_ID": testID, "RUNNER_APPEARANCE": "dark",
      "RUNNER_LARGE_TEXT": largeText ? "1" : "0",
      "RUNNER_CHAT_SCENARIO": chatScenario,
      "RUNNER_CHAT_REDUCE_MOTION": reduceMotion ? "1" : "0",
      "RUNNER_CHAT_SETUP_FIXTURE": setupFixture ? "1" : "0",
    ]
    app.launch()
    let ready = XCTNSPredicateExpectation(
      predicate: NSPredicate(format: "exists == true AND value == %@", "Fixtures ready"),
      object: app.buttons["navigation.settings"])
    XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed)
    let chat = app.buttons["Chat"].firstMatch
    XCTAssertTrue(chat.waitForExistence(timeout: 5))
    chat.tap()
    XCTAssertTrue(element(expectProfile ? "chat.profile.age" : "chat.composer").waitForExistence(timeout: 5))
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

  private func accessibleText(_ target: XCUIElement) -> String {
    ([target] + target.descendants(matching: .any).allElementsBoundByIndex)
      .flatMap { [$0.label, $0.value as? String ?? ""] }
      .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func revealTranscriptControl(_ target: XCUIElement) {
    let scroll = app.scrollViews["chat.transcript"]
    XCTAssertTrue(scroll.waitForExistence(timeout: 5))
    let window = app.windows.firstMatch
    var previousTargetY: CGFloat?
    var useInteriorDrag = false
    for _ in 0..<32 {
      let viewport = scroll.frame.intersection(window.frame)
      let top = max(viewport.minY, app.navigationBars.firstMatch.frame.maxY) + 8
      let prompts = app.scrollViews["chat.prompts"]
      let bottom = min(viewport.maxY, element("chat.composer").frame.minY,
        prompts.exists ? prompts.frame.minY : .greatestFiniteMagnitude) - 12
      let height = bottom - top
      guard height > 44 else {
        XCTFail("Expected a usable transcript viewport above the composer")
        return
      }
      var down = false
      var distance = height * 0.55
      if target.exists {
        let frame = target.frame
        if frame.minY >= top, frame.maxY <= bottom {
          if target.isHittable { return }
          continue
        }
        let stalled = previousTargetY.map { abs(frame.minY - $0) < 2 } ?? false
        if stalled { useInteriorDrag.toggle() }
        previousTargetY = frame.minY
        down = frame.minY < top
        let overshoot = down ? top - frame.minY : frame.maxY - bottom
        // Native swipes traverse long cards efficiently. Switch to measured
        // alignment near the control so accessibility-size rows do not overshoot.
        if overshoot > height * 1.5, !stalled {
          if down { scroll.swipeDown() } else { scroll.swipeUp() }
          continue
        }
        distance = min(max(12, overshoot + 8), height * 0.55)
      }
      let startY = top + height * (down ? 0.2 : 0.8)
      let endY = startY + (down ? distance : -distance)
      let origin = window.coordinate(withNormalizedOffset: .zero)
      // Leading card padding avoids the chart and the trailing scrollbar's
      // enlarged hit region. Try an interior path if a drag did not move content.
      let absoluteX = useInteriorDrag ? viewport.minX + viewport.width * 0.85 : viewport.minX + 32
      let x = absoluteX - window.frame.minX
      origin.withOffset(CGVector(dx: x, dy: startY - window.frame.minY))
        .press(forDuration: 0.1, thenDragTo: origin.withOffset(CGVector(
          dx: x, dy: endY - window.frame.minY)),
          withVelocity: .slow, thenHoldForDuration: 0.3)
    }
    XCTAssertTrue(target.isHittable, "Expected the workout card control to scroll into view")
  }

  private func revealFormControl(_ target: XCUIElement) {
    let window = app.windows.firstMatch
    for _ in 0..<12 {
      let navigation = app.navigationBars.allElementsBoundByIndex.last
      let top = (navigation?.frame.maxY ?? window.frame.minY) + 8
      let keyboard = app.keyboards.firstMatch
      let bottom = min(window.frame.maxY, keyboard.exists ? keyboard.frame.minY : window.frame.maxY) - 16
      if target.exists {
        let frame = target.frame
        if frame.minY >= top, frame.maxY <= bottom, target.isHittable { return }
      }
      let upwards = !target.exists || target.frame.midY >= (top + bottom) / 2
      let startY = top + (bottom - top) * (upwards ? 0.8 : 0.2)
      let endY = top + (bottom - top) * (upwards ? 0.2 : 0.8)
      let origin = window.coordinate(withNormalizedOffset: .zero)
      origin.withOffset(CGVector(dx: window.frame.width * 0.92, dy: startY - window.frame.minY))
        .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(
          dx: window.frame.width * 0.92, dy: endY - window.frame.minY)),
          withVelocity: .slow, thenHoldForDuration: 0.2)
    }
    XCTAssertTrue(target.exists && target.isHittable, "Expected the settings control to scroll into view")
  }

  private func configureHeartRateZones() {
    app.buttons["Latest"].firstMatch.tap()
    app.buttons["navigation.settings"].tap()
    let zones = app.buttons["settings.zones"]
    revealFormControl(zones)
    zones.tap()
    let maximum = app.textFields["zones.maximum"]
    XCTAssertTrue(maximum.waitForExistence(timeout: 5))
    revealFormControl(maximum)
    maximum.tap()
    maximum.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 4) + "190")
    app.buttons["zones.generate"].tap()
    app.buttons["zones.keyboardDone"].tap()
    XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
    let save = app.buttons["zones.save"]
    revealFormControl(save)
    XCTAssertTrue(save.isEnabled)
    save.tap()
    XCTAssertTrue(save.waitForNonExistence(timeout: 10))
    XCTAssertTrue(app.buttons["settings.done"].waitForExistence(timeout: 5))
    app.buttons["settings.done"].tap()
    app.buttons["Chat"].firstMatch.tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
  }

  private func expandWorkoutDetails() {
    let expand = element("chat.context.expand")
    XCTAssertTrue(expand.waitForExistence(timeout: 5))
    revealTranscriptControl(expand)
    expand.tap()
    XCTAssertTrue(element("chat.context.details").waitForExistence(timeout: 5))
  }

  private func newChat() {
    app.buttons["chat.new"].tap()
    XCTAssertTrue(element("chat.empty.title").waitForExistence(timeout: 5))
  }

  func testHistoricalWorkoutStartsNewChatAndRestoresItsOwnSummary() {
    launch()
    XCTAssertTrue(accessibleText(element("chat.context.metric.duration")).contains("25:00"))
    let originalTitle = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    replaceDraft(with: "Keep this draft for the latest run")

    app.buttons["chat.workouts"].tap()
    let older = app.buttons["chat.workouts.run.00000000-0000-0000-0000-000000000002"]
    XCTAssertTrue(older.waitForExistence(timeout: 5))
    older.tap()
    XCTAssertTrue(element("chat.empty.title").waitForExistence(timeout: 5))
    XCTAssertEqual(userMessages.count, 0)
    XCTAssertTrue(accessibleText(element("chat.context.metric.duration")).contains("25:30"))
    XCTAssertEqual(composer.value as? String, composer.placeholderValue)
    _ = choosePrompt("takeaways")
    app.buttons["chat.send"].tap()
    _ = waitForReply()

    app.buttons["chat.history"].tap()
    let saved = app.buttons.matching(identifier: "chat.history.row")
    XCTAssertEqual(saved.count, 2)
    saved.matching(NSPredicate(format: "label CONTAINS %@", originalTitle)).firstMatch.tap()
    XCTAssertTrue((composer.value as? String ?? "").contains("Keep this draft"))
    revealTranscriptControl(element("chat.context.metric.duration"))
    XCTAssertTrue(accessibleText(element("chat.context.metric.duration")).contains("25:00"))
    newChat()
    XCTAssertTrue(accessibleText(element("chat.context.metric.duration")).contains("25:00"))
  }

  func testWorkoutPickerCancellationKeepsDraftAndEmptyHistoryIsExplained() {
    launch()
    replaceDraft(with: "Tell me about this run")
    app.buttons["chat.workouts"].tap()
    XCTAssertTrue(app.buttons["chat.workouts.cancel"].waitForExistence(timeout: 5))
    app.buttons["chat.workouts.cancel"].tap()
    XCTAssertTrue((composer.value as? String ?? "").contains("Tell me about this run"))
    app.terminate()
    launch(scenario: "empty")
    app.buttons["chat.workouts"].tap()
    XCTAssertTrue(element("chat.workouts.empty").waitForExistence(timeout: 5))
    app.buttons["chat.workouts.cancel"].tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
  }

  func testHeartRateZonesAreVisibleWithoutExpandingSummary() {
    launch()
    // Zones are deliberately unset by default; exercise the same explicit
    // configuration a runner uses before verifying measured zone durations.
    configureHeartRateZones()
    XCTAssertFalse(element("chat.context.details").exists)
    let zones = element("chat.context.zones")
    revealTranscriptControl(element("chat.context.zone.3"))
    XCTAssertTrue(zones.exists)
    XCTAssertTrue(accessibleText(zones).contains("bpm"))
    XCTAssertTrue(element("chat.context.zones.coverage").exists)
    XCTAssertFalse(element("chat.context.details").exists)
  }

  func testWorkoutPickerSupportsGermanLargeText() {
    launch(language: "de", largeText: true)
    app.buttons["chat.workouts"].tap()
    let older = app.buttons["chat.workouts.run.00000000-0000-0000-0000-000000000002"]
    XCTAssertTrue(older.waitForExistence(timeout: 5))
    XCTAssertTrue(older.isHittable)
    older.tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(element("chat.context.metric.duration")).contains("25:30"))
  }

  func testRecordedAppleZonesAppearWithoutRunnerSettingsAndOverrideManualZones() {
    launch(scenario: "apple-zones")
    let source = element("chat.context.zones.source")
    revealTranscriptControl(source)
    XCTAssertTrue(accessibleText(source).contains("Recorded in Apple Health"))
    XCTAssertTrue(accessibleText(source).contains("Automatic zones"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.1")).contains("Upper bound: 130 bpm"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.3")).contains("10:00"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.3")).contains("145–160 bpm"))
    XCTAssertFalse(element("chat.context.zones.unavailable").exists)
    configureHeartRateZones()
    revealTranscriptControl(element("chat.context.zone.3"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.3")).contains("10:00"))
    XCTAssertTrue(accessibleText(element("chat.context.zones.source")).contains("Recorded in Apple Health"))
    XCTAssertFalse(element("chat.context.zones.below").exists)
  }

  func testRecordedAppleZonesFollowSelectedWorkoutAndSavedConversation() {
    launch(scenario: "apple-zones")
    let originalTitle = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    app.buttons["chat.workouts"].tap()
    let older = app.buttons["chat.workouts.run.00000000-0000-0000-0000-000000000002"]
    XCTAssertTrue(older.waitForExistence(timeout: 5))
    older.tap()
    revealTranscriptControl(element("chat.context.zone.3"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.3")).contains("10:12"))
    XCTAssertTrue(accessibleText(element("chat.context.zones.source")).contains("Zones set in Health"))
    _ = choosePrompt("takeaways")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    app.buttons["chat.history"].tap()
    let original = app.buttons.matching(identifier: "chat.history.row")
      .matching(NSPredicate(format: "label CONTAINS %@", originalTitle)).firstMatch
    XCTAssertTrue(original.waitForExistence(timeout: 5))
    original.tap()
    revealTranscriptControl(element("chat.context.zone.3"))
    XCTAssertTrue(accessibleText(element("chat.context.zone.3")).contains("10:00"))
    XCTAssertTrue(accessibleText(element("chat.context.zones.source")).contains("Automatic zones"))
  }

  func testAllNineRecordedAppleZonesRemainAvailableInGermanLargeText() {
    launch(scenario: "apple-zones", language: "de", largeText: true)
    app.buttons["chat.workouts"].tap()
    let custom = app.buttons["chat.workouts.run.00000000-0000-0000-0000-000000000003"]
    XCTAssertTrue(custom.waitForExistence(timeout: 5))
    for _ in 0..<5 where !custom.isHittable { element("chat.workouts.list").swipeUp() }
    custom.tap()
    let ninth = element("chat.context.zone.9")
    revealTranscriptControl(ninth)
    XCTAssertTrue(accessibleText(ninth).contains("Zone 9"))
    XCTAssertTrue(accessibleText(ninth).contains("200 bpm"))
    XCTAssertTrue(accessibleText(element("chat.context.zones.source")).contains("Trainingsspezifische Zonen"))
    XCTAssertFalse(element("chat.context.zones.unavailable").exists)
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

  func testWorkoutCardShowsRecordedPaceGraphAndExpandableSummary() {
    launch()
    let context = element("chat.context")
    XCTAssertTrue(context.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(context).contains("5.00 km"))
    XCTAssertTrue(element("chat.context.chart").waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.context.chart.unavailable").exists)
    XCTAssertFalse(element("chat.context.details").exists, "Detailed metrics start collapsed")

    expandWorkoutDetails()
    let heartRate = element("chat.context.metric.heartRate")
    XCTAssertTrue(heartRate.exists)
    XCTAssertTrue(accessibleText(heartRate).lowercased().contains("bpm"))
    let energy = element("chat.context.metric.activeEnergy")
    XCTAssertTrue(energy.exists)
    XCTAssertTrue(accessibleText(energy).contains("382"))
    XCTAssertTrue(accessibleText(energy).contains("kcal"))
    XCTAssertTrue(element("chat.context.metric.elapsed").exists)
    XCTAssertTrue(element("chat.context.splits").exists)

    // Some devices record power/cadence and others do not. The populated
    // fixture records power; cadence is deliberately absent and must not be invented.
    let power = element("chat.context.metric.power")
    if power.exists { XCTAssertTrue(accessibleText(power).contains("W")) }
    XCTAssertTrue(accessibleText(element("chat.context.metric.cadence")).contains("Cadence unavailable"))
    let expand = element("chat.context.expand")
    revealTranscriptControl(expand)
    expand.tap()
    XCTAssertTrue(element("chat.context.details").waitForNonExistence(timeout: 5))
    XCTAssertTrue(element("chat.context.chart").exists)
  }

  func testCadenceMatchesAcrossHistoryWorkoutSummaryAndChat() {
    launch(scenario: "cadence")
    expandWorkoutDetails()
    let chatCadence = element("chat.context.metric.cadence")
    XCTAssertTrue(chatCadence.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(chatCadence).contains("171 spm"))
    let activeCalories = accessibleText(element("chat.context.metric.activeEnergy"))
    let totalCalories = accessibleText(element("chat.context.metric.totalEnergy"))
    XCTAssertTrue(activeCalories.contains("Active calories") && activeCalories.contains("287 kcal"))
    XCTAssertTrue(totalCalories.contains("Total calories") && totalCalories.contains("331.96 kcal"))

    app.buttons["Latest"].firstMatch.tap()
    let summary = element("run.averageCadence")
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(element("run.energy")).contains("287 kcal"))
    XCTAssertTrue(accessibleText(element("run.totalEnergy")).contains("331.96 kcal"))
    XCTAssertTrue(accessibleText(summary).contains("171 spm"))

    app.buttons["History"].firstMatch.tap()
    let latest = app.buttons["history.run.00000000-0000-0000-0000-000000000001"]
    let older = app.buttons["history.run.00000000-0000-0000-0000-000000000002"]
    XCTAssertTrue(latest.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(latest).contains("171 spm"))
    XCTAssertTrue(accessibleText(older).contains("168 spm"))
    let history = app.scrollViews.firstMatch
    for _ in 0..<5 where !older.isHittable { history.swipeUp() }
    XCTAssertTrue(older.isHittable)
    older.tap()
    XCTAssertTrue(app.navigationBars["Run Details"].waitForExistence(timeout: 5))
    XCTAssertTrue(summary.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(summary).contains("168 spm"))
  }

  func testWorkoutCardUsesImperialDistanceAndPaceWithCanonicalHeartRateAndEnergy() {
    launch(units: "imperial")
    let context = element("chat.context")
    XCTAssertTrue(context.waitForExistence(timeout: 5))
    let summary = accessibleText(context)
    XCTAssertTrue(summary.contains("3.11 mi"), "The five-kilometer fixture should display in miles")
    XCTAssertTrue(summary.contains("/mi"), "Pace and graph units should follow the selected unit system")
    XCTAssertTrue(element("chat.context.chart").exists)
    expandWorkoutDetails()
    XCTAssertTrue(accessibleText(element("chat.context.metric.heartRate")).lowercased().contains("bpm"))
    XCTAssertTrue(accessibleText(element("chat.context.metric.activeEnergy")).contains("382"))
    XCTAssertTrue(accessibleText(element("chat.context.metric.activeEnergy")).contains("kcal"))
    XCTAssertTrue(element("chat.context.splits").exists)
  }

  func testPartialWorkoutUsesChartFallbackAndKeepsAvailableEnergy() {
    launch(scenario: "partial")
    XCTAssertTrue(element("chat.context").waitForExistence(timeout: 5))
    XCTAssertTrue(element("chat.context.chart.unavailable").waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.context.chart").exists, "No pace samples may be invented from a missing distance")
    XCTAssertTrue(element("chat.context.zones.unavailable").waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.context.zone.3").exists, "Missing zone measurements must not be invented")
    expandWorkoutDetails()
    XCTAssertTrue(element("chat.context.metric.activeEnergy").exists)
    XCTAssertTrue(accessibleText(element("chat.context.metric.activeEnergy")).contains("382"))
    XCTAssertTrue(accessibleText(element("chat.context.metric.totalEnergy")).contains("Not recorded"))
    XCTAssertFalse(element("chat.context.splits").exists)
  }

  func testGermanLargeTextWorkoutCardCanExpandAndReadRecordedDetails() throws {
    launch(language: "de", largeText: true, reduceMotion: true)
    XCTAssertTrue(element("chat.context.chart").waitForExistence(timeout: 5))
    expandWorkoutDetails()
    let heartRate = element("chat.context.metric.heartRate")
    XCTAssertTrue(heartRate.exists)
    XCTAssertTrue(accessibleText(heartRate).lowercased().contains("herzfrequenz"))
    revealTranscriptControl(heartRate)
    try app.performAccessibilityAudit(for: [.textClipped, .sufficientElementDescription])
    let energy = element("chat.context.metric.activeEnergy")
    XCTAssertTrue(energy.exists)
    revealTranscriptControl(energy)
    XCTAssertTrue(energy.isHittable)
    XCTAssertTrue(element("chat.context.splits").exists)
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

  private func revealSetupControl(_ target: XCUIElement) {
    // A presented sheet leaves the transcript in the accessibility tree behind it.
    let scroll = app.scrollViews.element(boundBy: max(0, app.scrollViews.count - 1))
    for _ in 0..<8 {
      let top = app.navigationBars.allElementsBoundByIndex.last?.frame.maxY
        ?? app.windows.firstMatch.frame.minY
      let save = app.buttons["chat.profile.save"]
      let bottom = save.exists ? save.frame.minY : scroll.frame.maxY - 12
      if target.exists {
        let frame = target.frame
        if frame.minY >= top + 8, frame.maxY <= bottom - 8, target.isHittable { return }
        let moveDown = frame.minY < top + 8
        let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: moveDown ? 0.3 : 0.75))
        let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: moveDown ? 0.7 : 0.3))
        start.press(forDuration: 0.05, thenDragTo: end)
      } else {
        scroll.swipeUp()
      }
    }
    XCTAssertTrue(target.isHittable)
  }

  private func profileWheel(_ identifier: String) -> XCUIElement {
    let picker = element(identifier)
    return picker.elementType == .pickerWheel ? picker : picker.pickerWheels.firstMatch
  }

  func testFirstChatCollectsNativeProfileWheelsAndExplicitConsent() {
    launch(setupFixture: true, expectProfile: true)
    XCTAssertFalse(element("chat.composer").exists)
    let age = profileWheel("chat.profile.age")
    XCTAssertTrue(age.exists)
    let profileScreenshot = XCTAttachment(screenshot: app.screenshot())
    profileScreenshot.name = "First-chat native profile wheels (fixture data)"
    profileScreenshot.lifetime = .keepAlways
    add(profileScreenshot)
    age.adjust(toPickerWheelValue: "35 years")
    let gender = profileWheel("chat.profile.gender")
    revealSetupControl(gender)
    gender.adjust(toPickerWheelValue: "Non-binary")
    XCTAssertEqual(gender.value as? String, "Non-binary")
    let height = profileWheel("chat.profile.heightCm")
    revealSetupControl(height)
    height.adjust(toPickerWheelValue: "180 cm")
    let heightUnits = element("chat.profile.heightUnit")
    revealSetupControl(heightUnits)
    heightUnits.buttons["ft + in"].tap()
    XCTAssertTrue(profileWheel("chat.profile.heightFeet").exists)
    XCTAssertTrue(profileWheel("chat.profile.heightInches").exists)
    heightUnits.buttons["cm"].tap()
    XCTAssertTrue((profileWheel("chat.profile.heightCm").value as? String ?? "").contains("180"))
    let weight = profileWheel("chat.profile.weightKg")
    revealSetupControl(weight)
    weight.adjust(toPickerWheelValue: "75 kg")
    let weightUnits = element("chat.profile.weightUnit")
    revealSetupControl(weightUnits)
    weightUnits.buttons["lb"].tap()
    XCTAssertTrue(profileWheel("chat.profile.weightLb").exists)
    weightUnits.buttons["kg"].tap()
    XCTAssertTrue((profileWheel("chat.profile.weightKg").value as? String ?? "").contains("75"))
    app.buttons["chat.profile.save"].tap()
    XCTAssertTrue(app.buttons["chat.consent.accept"].waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.composer").exists)
    app.buttons["chat.consent.accept"].tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
    _ = choosePrompt("performance")
    app.buttons["chat.send"].tap()
    _ = waitForReply()
    XCTAssertEqual(userMessages.count, 1)
  }

  func testImportNoticeOnlyIntroducesEmptyLiveChat() {
    launch(scenario: "empty", setupFixture: true, expectProfile: true)
    app.buttons["chat.profile.cancel"].tap()
    let notice = element("chat.importNotice")
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(notice).contains("No workouts imported yet"))

    let setup = app.buttons["chat.setup.start"]
    revealSetupControl(setup)
    setup.tap()
    XCTAssertTrue(app.buttons["chat.profile.save"].waitForExistence(timeout: 5))
    app.buttons["chat.profile.save"].tap()
    XCTAssertTrue(app.buttons["chat.consent.accept"].waitForExistence(timeout: 5))
    app.buttons["chat.consent.accept"].tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["chat.prompt.performance"].exists)
    XCTAssertEqual(choosePrompt("startRunning"), "How do I start running?")
    app.buttons["chat.send"].tap()
    XCTAssertTrue(responseText(waitForReply()).contains("comfortable running effort"))
    XCTAssertFalse(notice.exists)
    XCTAssertTrue(element("chat.context.none").exists)
    app.buttons["chat.new"].tap()
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.context.none").exists)
  }

  func testGermanImportNoticeInEmptyLiveChat() {
    launch(scenario: "empty", language: "de", setupFixture: true, expectProfile: true)
    app.buttons["chat.profile.cancel"].tap()
    let notice = element("chat.importNotice")
    XCTAssertTrue(notice.waitForExistence(timeout: 5))
    XCTAssertTrue(accessibleText(notice).contains("Noch keine Trainings importiert"))
  }

  func testSetupCancellationAndSavedProfileDoNotCauseRepeatedPrompts() {
    launch(setupFixture: true, expectProfile: true)
    app.buttons["chat.profile.cancel"].tap()
    XCTAssertFalse(element("chat.composer").exists)
    let setup = app.buttons["chat.setup.start"]
    XCTAssertTrue(setup.waitForExistence(timeout: 5))
    XCTAssertFalse(element("chat.importNotice").exists)
    revealSetupControl(setup)
    setup.tap()
    XCTAssertTrue(app.buttons["chat.profile.save"].waitForExistence(timeout: 5))
    let unsetGender = profileWheel("chat.profile.gender")
    XCTAssertTrue(unsetGender.exists)
    XCTAssertEqual(unsetGender.value as? String, "Not set")
    app.buttons["chat.profile.save"].tap()
    XCTAssertTrue(app.buttons["chat.consent.cancel"].waitForExistence(timeout: 5))
    app.buttons["chat.consent.cancel"].tap()
    XCTAssertFalse(element("chat.composer").exists)
    let review = app.buttons["chat.consent.review"]
    XCTAssertTrue(review.waitForExistence(timeout: 5))
    revealSetupControl(review)
    review.tap()
    XCTAssertTrue(app.buttons["chat.consent.accept"].waitForExistence(timeout: 5))
    app.buttons["chat.consent.accept"].tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
    app.buttons["Latest"].firstMatch.tap()
    app.buttons["Chat"].firstMatch.tap()
    XCTAssertTrue(element("chat.composer").waitForExistence(timeout: 5))
    XCTAssertFalse(app.buttons["chat.profile.cancel"].exists)
    XCTAssertFalse(app.buttons["chat.consent.accept"].exists)
    app.terminate()
    launch(setupFixture: true)
    XCTAssertFalse(app.buttons["chat.profile.cancel"].exists)
    XCTAssertFalse(app.buttons["chat.consent.accept"].exists)
  }
}
