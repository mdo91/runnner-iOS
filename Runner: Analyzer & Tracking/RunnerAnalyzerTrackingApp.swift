import RunCore
import FirebaseAppCheck
import FirebaseCore
import FirebaseAuth
import SwiftData
import SwiftUI

@main struct RunnerAnalyzerTrackingApp: App {
  @StateObject private var health = HealthKitManager()
  @StateObject private var account: AccountManager
  @StateObject private var training = TrainingSettings()
  @StateObject private var historySync = HistorySyncManager()
  @StateObject private var pro = ProStore()
  @StateObject private var chat: ChatModel
  @StateObject private var chatProfile = ChatProfileStore(defaults: AppRuntime.defaults)
  @StateObject private var coachPlan = CoachPlanStore.local()
  @StateObject private var coachAI = CoachAIModel.local()
  @Environment(\.scenePhase) private var scenePhase
  private let container: ModelContainer
  init() {
    RunnerStyle.configureNativeAppearance()
    if !AppRuntime.isFixture,
      Bundle.main.path(forResource: "GoogleService-Info", ofType: "plist") != nil
    {
      AppCheck.setAppCheckProviderFactory(AttestationFactory())
      FirebaseApp.configure()
    }
    let account = AccountManager()
    if AppRuntime.isFixture, AppRuntime.scenario?.hasPrefix("coach") != true,
      ProcessInfo.processInfo.environment["RUNNER_PRO_FIXTURE"] == nil
    {
      account.signedIn = true
      account.userID = "fixture-account"
    }
    _account = StateObject(wrappedValue: account)
    let chatService: any ChatServicing
    #if DEBUG
      if AppRuntime.isFixture {
        chatService = ProcessInfo.processInfo.environment["RUNNER_CHAT_SETUP_FIXTURE"] == "1"
          ? FixtureSetupChatService() : MockChatService()
      } else { chatService = LiveChatService() }
    #else
      chatService = LiveChatService()
    #endif
    _chat = StateObject(wrappedValue: ChatModel(service: chatService, defaults: AppRuntime.defaults))
    do {
      #if DEBUG
        if PreviewFixtures.enabled {
          container = try ModelContainer(
            for: RecordedRun.self, HealthCheckpoint.self, HealthMeasurement.self,
            CloudSyncCheckpoint.self, DeletedHealthRecord.self, ChatConversation.self, ChatMessage.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
          try PreviewFixtures.install(in: container.mainContext)
        } else {
          container = try Self.localContainer()
        }
      #else
        container = try Self.localContainer()
      #endif
    } catch { fatalError("Unable to open local workout storage: \(error.localizedDescription)") }
  }
  private static func localContainer() throws -> ModelContainer {
    let directory = URL.applicationSupportDirectory.appendingPathComponent(
      "RunnerHealth", isDirectory: true)
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
    var url = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try url.setResourceValues(values)
    return try ModelContainer(
      for: RecordedRun.self, HealthCheckpoint.self, HealthMeasurement.self,
      CloudSyncCheckpoint.self, DeletedHealthRecord.self, ChatConversation.self, ChatMessage.self,
      configurations: ModelConfiguration(
        url: directory.appendingPathComponent("runs.store"), cloudKitDatabase: .none))
  }
  var body: some Scene {
    WindowGroup {
      ReleaseRootView().environmentObject(health).environmentObject(account)
        .environmentObject(historySync).environmentObject(training).environmentObject(chat)
        .environmentObject(pro)
        .environmentObject(chatProfile).environmentObject(coachPlan).environmentObject(coachAI)
        .defaultAppStorage(AppRuntime.defaults)
        .environment(\.calendar, AppRuntime.calendar)
        .environment(\.timeZone, AppRuntime.calendar.timeZone)
        .preferredColorScheme(.dark)
        .tint(RunnerStyle.accent)
        .modifier(FixtureTextSize())
        .task { await pro.start() }
        #if RUNNER_SANDBOX_CHECK
        .task(id: pro.isSandboxPurchase) {
          guard ProcessInfo.processInfo.environment["RUNNER_SANDBOX_CHECK"] == "1",
            !AppRuntime.isFixture else { return }
          await APIClient.checkSandboxAccess(pro)
        }
        #endif
        .task {
          chat.configure(context: container.mainContext)
          bindChatSession()
          if !AppRuntime.isFixture { health.configure(container.mainContext) }
          await APIClient.flushProChatDeletion()
          await coachAI.flushDeletion()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
          guard phase == .active, !AppRuntime.isFixture else { return }
          health.configure(container.mainContext)
          Task { await health.sync() }
        }
        .onChange(of: pro.ownerID) { _, _ in bindChatSession() }
        .onChange(of: pro.isPro) { _, _ in bindChatSession() }
        .onChange(of: account.userID) { _, _ in bindChatSession() }
        .onChange(of: account.signedIn) { _, _ in bindChatSession() }
        .onChange(of: chatProfile.profile) { _, _ in bindChatSession() }
        .onChange(of: chatProfile.consentVersion) { _, _ in bindChatSession() }
        .onChange(of: scenePhase) { _, phase in
          if phase == .active {
            Task {
              await pro.refresh()
              await APIClient.flushProChatDeletion()
              await coachAI.flushDeletion()
              await account.checkAppleCredentialState()
              if let uid = account.userID { await APIClient.flushChatDataDeletion(expectedUID: uid) }
            }
          }
        }
        .onReceive(NotificationCenter.default.publisher(for: .runnerAccountDeletionWillBegin)) { _ in
          chat.stop()
        }
        .onChange(of: account.deletedUserID) { _, uid in
          guard let uid else { return }
          chat.stop()
          do { try chat.deleteAccountData(uid: uid) } catch { account.message = "Chat.error.storage".localized }
          chatProfile.delete(uid: uid)
          bindChatSession()
        }
    }.modelContainer(container)
  }
  private func bindChatSession() {
    let uid = account.signedIn ? account.userID : nil
    chat.bindStore(pro, profileStore: chatProfile, legacyUID: uid)
    if let uid, !AppRuntime.isFixture { Task { await APIClient.flushChatDataDeletion(expectedUID: uid) } }
  }

}

private struct FixtureTextSize: ViewModifier {
  @Environment(\.dynamicTypeSize) private var size
  func body(content: Content) -> some View {
    content.environment(\.dynamicTypeSize, AppRuntime.largeText ? .accessibility3 : size)
  }
}
