import RunCore
import SwiftData
import SwiftUI
import UIKit

struct ContentView: View {
  @Environment(\.modelContext) private var context
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var health: HealthKitManager
  @EnvironmentObject private var account: AccountManager
  @EnvironmentObject private var historySync: HistorySyncManager
  @EnvironmentObject private var chat: ChatModel
  @EnvironmentObject private var pro: ProStore
  @Query private var deletions: [DeletedHealthRecord]
  @Query(sort: \RecordedRun.start, order: .reverse) private var rows: [RecordedRun]
  @Query private var measurements: [HealthMeasurement]
  @AppStorage("units") private var unitRaw = "metric"
  @StateObject private var analytics = AnalyticsStore()
  @State private var settings = false
  @State private var selectedTab = 0
  @State private var previousTab = 0
  @State private var showChatOffer = false
  @State private var showCoachChat = false

  @State private var resumeChat = false

  private func resumeChatIfUnlocked() {
    defer { resumeChat = false }
    guard resumeChat, pro.isPro else { return }
    if AppRuntime.coachEnabled { showCoachChat = true }
    else { selectedTab = 3 }
  }

  private var chatDestination: some View {
    Group {
      if pro.isPro {
        ChatScreen(rows: rows, units: units)
          .id(pro.ownerID)
      }
    }
  }
  private var units: UnitSystem { UnitSystem(rawValue: unitRaw) ?? .metric }
  var body: some View {
    TabView(selection: $selectedTab) {
      NavigationStack {
        Group {
          if let latest = latestWorkout {
            RunDetailScreen(
              row: latest.row, run: latest.run, measurements: measurements,
              units: units, latest: true)
          } else {
            latestWithoutSavedWorkout
          }
        }.modifier(RunnerTabBarStyle()).navigationTitle("Common.Copy.latestRun.text".localized).toolbar {
          ToolbarItem(placement: .topBarTrailing) {
            Button {
              settings = true
            } label: {
              Image(systemName: "slider.horizontal.3")
            }.accessibilityLabel("Common.Copy.settings.text".localized).accessibilityIdentifier("navigation.settings")
              .accessibilityValue(
                AppRuntime.isFixture ? (analytics.loading ? "Loading fixtures" : "Fixtures ready") : "")
          }
        }
      }.tabItem { tabLabel("Common.Copy.latest.text", symbol: "figure.run", index: 0) }.tag(0)
      NavigationStack {
        HistoryScreen(rows: rows, measurements: measurements, units: units)
          .modifier(RunnerTabBarStyle())
      }
        .tabItem { tabLabel("Common.Copy.history.text", symbol: "clock", index: 1) }.tag(1)
      NavigationStack {
        ActivityScreen(rows: rows, measurements: measurements, units: units)
          .modifier(RunnerTabBarStyle())
      }
        .tabItem { tabLabel("Common.Copy.activity.text", symbol: "chart.bar.xaxis", index: 2) }.tag(2)
      NavigationStack {
        if AppRuntime.coachEnabled {
          CoachScreen().toolbar {
            ToolbarItem(placement: .topBarTrailing) {
              Button {
                if pro.isPro { showCoachChat = true }
                else { showChatOffer = true }
              } label: {
                Label(coachText("legacy.title"), systemImage: "clock.arrow.circlepath")
              }
            }
          }
          .navigationDestination(isPresented: $showCoachChat) { chatDestination }
        } else {
          chatDestination
        }
      }.modifier(RunnerTabBarStyle()).tabItem {
        if AppRuntime.coachEnabled {
          Label(coachText("title"), systemImage: "figure.run.circle")
            .accessibilityIdentifier("coach.tab")
        } else {
          tabLabel("Chat.tab", symbol: "bubble.left.and.bubble.right", index: 3)
        }
      }.tag(3)

    }.tint(RunnerStyle.accent).background(RunnerStyle.background).scrollEdgeEffectStyle(
      .hard, for: .bottom
    )
    .environmentObject(analytics)
    .onChange(of: selectedTab) { _, value in
      if value != 3 {
        previousTab = value
        chat.stop()
      } else if !AppRuntime.coachEnabled && !pro.isPro {
        // TabView has already selected Chat. Write the previous tab back so the
        // native selection and the SwiftUI selection agree after dismissal.
        selectedTab = previousTab
        showChatOffer = true
      }
    }
    .onChange(of: scenePhase) { _, value in if value != .active { chat.stop() } }
    .task(id: rows.map(\.payload)) {
      #if DEBUG
        if AppRuntime.scenario == "health-connected-cached" {
          // Exercise the saved workout path even when the history calculation is still pending.
          do { try await Task.sleep(for: .seconds(25)) }
          catch { return }
        }
      #endif
      await analytics.refresh(payloads: rows.map(\.payload))
    }
    .fullScreenCover(isPresented: $showChatOffer, onDismiss: resumeChatIfUnlocked) {
      ProPaywall { resumeChat = true }
    }
    .onChange(of: pro.isPro) { _, hasAccess in
      guard !hasAccess else { return }
      if showCoachChat || (selectedTab == 3 && !AppRuntime.coachEnabled) {
        chat.stop()
        showCoachChat = false
        if !AppRuntime.coachEnabled { selectedTab = previousTab }
        showChatOffer = true
      }
    }
    .sheet(isPresented: $settings) { SettingsScreen().presentationDragIndicator(.visible) }
    .onChange(of: historyKey, initial: true) { _, _ in
      historySync.selectAccount(account.userID)
      if !health.isSyncing { Task { await historySync.sync(context: context, account: account) } }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { Task { await historySync.sync(context: context, account: account) } }
    }

  }
  private var latestWorkout: (row: RecordedRun, run: RunData)? {
    if let row = rows.first, let run = analytics.snapshot.runs.first,
      run.id == row.id, run.importedAt == row.importedAt {
      return (row, run)
    }
    // The latest saved workout can render before analytics processes the full history.
    for row in rows {
      if let run = row.run { return (row, run) }
    }
    return nil
  }

  private var latestWithoutSavedWorkout: some View {
    ScrollView {
      VStack(spacing: 12) {
        if !health.isHealthDataAvailable {
          EmptyState(
            symbol: "heart",
            title: "Common.Copy.appleHealth.text".localized,
            detail: "HealthKitManager.Copy.healthDataIsUnavailableOnThisDevice.text".localized)
        } else if health.isSyncing || (health.didRequestAccess && (!health.hasFinishedInitialSync || analytics.loading)) {
          ProgressView("ContentView.Copy.findingYourLatestRun.text".localized)
            .tint(RunnerStyle.accent).padding(.top, 64)
            .accessibilityIdentifier("latest.loadingHealth")
        } else if health.didRequestAccess {
          let syncFailed = health.status != nil
          EmptyState(
            symbol: "figure.run",
            title: (syncFailed ? "ContentView.Copy.couldNotRefreshRuns.text" : "ContentView.Copy.noRunsFound.text").localized,
            detail: (syncFailed ? "ContentView.Copy.retryHealthRefresh.text"
              : "ContentView.Copy.noRunningWorkoutsAreAvailableRecordARunOn.text").localized)
            .accessibilityIdentifier("latest.emptyHealth")
          Button("ContentView.Copy.checkForRuns.text".localized) { Task { await health.sync() } }
            .buttonStyle(RunnerSecondaryButtonStyle()).controlSize(.large)
            .accessibilityIdentifier("latest.refreshHealth")
        } else {
          EmptyState(
            symbol: "figure.run",
            title: "ContentView.Copy.yourNextChapterStartsHere.text".localized,
            detail: "ContentView.Copy.connectAppleHealthToSeeYourLatestRunExplore.text".localized)
          Button("Common.Copy.connectAppleHealth.text".localized) { Task { await health.requestAccess() } }
            .buttonStyle(RunnerPrimaryButtonStyle()).controlSize(.large)
            .accessibilityIdentifier("latest.connectHealth")
          if let status = health.status {
            Text(status).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
              .padding(.horizontal, 24)
          }
        }
      }.frame(maxWidth: .infinity)
    }.refreshable { await health.sync() }
  }

  private func tabLabel(_ key: String, symbol: String, index: Int) -> some View {
    Label {
      Text(key.localized)
    } icon: {
      // SwiftUI can recreate tab images while scrolling; keep their contrast at the source.
      Image(uiImage: (UIImage(systemName: symbol) ?? UIImage()).withTintColor(
        UIColor(selectedTab == index ? RunnerStyle.accent : RunnerStyle.muted),
        renderingMode: .alwaysOriginal))
    }
  }
  private var historyKey: String {
    "\(account.userID ?? "")-\(health.isSyncing)-\(historySync.changeCounter)-\(historySync.changingConsent)-\(rows.map { "\($0.id)-\($0.importedAt.timeIntervalSince1970)-\($0.reportData?.hashValue ?? 0)-\($0.routeDeleted)" }.joined())-\(measurements.count)-\(deletions.count)"
  }
}
