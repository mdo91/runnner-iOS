import AuthenticationServices
import RunCore
import SwiftData
import StoreKit
import SwiftUI

struct SettingsScreen: View {
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.dismiss) private var dismiss
  @Environment(\.modelContext) private var context
  @EnvironmentObject private var health: HealthKitManager
  @EnvironmentObject private var account: AccountManager
  @EnvironmentObject private var historySync: HistorySyncManager
  @EnvironmentObject private var chat: ChatModel
  @EnvironmentObject private var chatProfile: ChatProfileStore
  @EnvironmentObject private var coachPlan: CoachPlanStore
  @EnvironmentObject private var coachAI: CoachAIModel
  @State private var chatSettingsSheet: ChatSettingsSheet?
  @AppStorage("units") private var units = "metric"
  @State private var targetError: String?
  @State private var deleteAccount = false
  @EnvironmentObject private var training: TrainingSettings
  @State private var clearLocal = false
  @State private var clearCloud = false
  @State private var showOnboarding = false
  @EnvironmentObject private var pro: ProStore
  @State private var showPlans = false
  @State private var manage = false
  private func showChatSettings(_ page: ChatSettingsSheet.Page) {
    guard let owner = pro.ownerID, owner == chatProfile.userID else { return }
    chatSettingsSheet = ChatSettingsSheet(page: page, owner: owner)
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          SettingsHeading("Runner Pro")
          if pro.isPro {
            Label("Pro.active".localized, systemImage: "checkmark.seal.fill")
              .foregroundStyle(RunnerStyle.accent)
          } else {
            Button("Pro.plans".localized) { showPlans = true }
              .accessibilityIdentifier("settings.pro")
          }
          Button("Pro.manage".localized) { manage = true }
        }
        Section {
          SettingsHeading("Common.Copy.appleHealth.text".localized)
          Text(
            "SettingsScreen.Copy.workoutsHeartRateGPSRoutesAndRunningMeasurementsAre.text".localized
          ).font(.subheadline)
          Button("Common.Copy.reviewHealthAccess.text".localized) { Task { await health.requestAccess() } }
          Text(
            "SettingsScreen.Copy.appleDoesNotRevealWhichReadPermissionsYouGranted.text".localized
          ).font(.caption).foregroundStyle(RunnerStyle.muted)
        }
        Section {
          SettingsHeading("Common.Copy.display.text".localized)
          Picker("Common.Copy.units.text".localized, selection: $units) {
            Text("Common.Copy.kilometers.text".localized).foregroundStyle(RunnerStyle.muted).tag("metric")
            Text("Common.Copy.miles.text".localized).foregroundStyle(RunnerStyle.muted).tag("imperial")
          }.pickerStyle(.inline)
        }
        Section {
          SettingsHeading("Common.Copy.privateByChoice.text".localized)
          if account.isRestoring {
            ProgressView("Chat.auth.restoring".localized)
          } else if account.signedIn {
            Label("SettingsScreen.Copy.signedInWithApple.text".localized, systemImage: "checkmark.circle.fill").foregroundStyle(
              .green)
            Button("Common.Copy.signOut.text".localized) { account.signOut() }.disabled(account.isWorking)
          } else {
            SignInWithAppleButton(
              .signIn, onRequest: { account.prepare($0) },
              onCompletion: { result in Task { await account.finish(result) } }
            ).signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black).frame(height: 48)
              .disabled(
                !AccountManager.configured || account.isWorking || account.isRestoring)
          }
          Toggle("SettingsScreen.Copy.iAm18OrOlder.text".localized, isOn: $account.adultConfirmed).onChange(
            of: account.adultConfirmed
          ) { _, value in
            AppRuntime.defaults.set(value, forKey: "adultConfirmed")
            if !value {
              chat.stop()
              chatProfile.withdrawConsent()
              if let uid = account.userID { APIClient.scheduleChatDataDeletion(uid: uid) }
            }
          }.accessibilityIdentifier("settings.adult")
          if let message = account.message { Text(message).font(.footnote) }
        }
        Section {
          SettingsHeading("Chat.settings.title".localized)
          Button("Chat.settings.profile".localized) { showChatSettings(.profile) }
            .disabled(chatProfile.userID == nil).accessibilityIdentifier("settings.chatProfile")
          Toggle("Chat.settings.consent".localized, isOn: Binding(
            get: { chatProfile.isReady },
            set: { enabled in
              if enabled { showChatSettings(chatProfile.profile == nil ? .profile : .consent) }
              else {
                chat.stop()
                chatProfile.withdrawConsent()
                if let uid = account.userID { APIClient.scheduleChatDataDeletion(uid: uid) }
              }
            }))
            .disabled(chatProfile.userID == nil)
            .accessibilityIdentifier("settings.chatConsent")
          Text("Chat.settings.sharing".localized).font(.footnote)
          Text("Chat.settings.limits".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
        }
        CoachAISettingsSection()
        Section {
          SettingsHeading("Common.Copy.cloudHistory.text".localized)
          Toggle(
            "Common.Copy.syncRunningHistory.text".localized,
            isOn: Binding(
              get: { historySync.enabled },
              set: { value in
                Task {
                  await historySync.configure(enabled: value, gps: value && historySync.gpsEnabled)
                }
              })
          ).disabled(!account.signedIn || historySync.changingConsent)
          Text(
            "SettingsScreen.Copy.withYourConsentRunnerStoresYourRunningHistoryMeasured.text".localized
          ).font(.footnote)
          Toggle(
            "SettingsScreen.Copy.alsoSyncPreciseGPSRoutes.text".localized,
            isOn: Binding(
              get: { historySync.gpsEnabled },
              set: { value in
                Task { await historySync.configure(enabled: historySync.enabled, gps: value) }
              })
          ).disabled(!account.signedIn || !historySync.enabled || historySync.changingConsent)
          Text(
            "SettingsScreen.Copy.gPSSharingIsASeparateChoiceRoutesRevealWhere.text".localized
          ).font(.footnote)
          if historySync.isSyncing || historySync.changingConsent { ProgressView() }
          if let message = historySync.message {
            Text(message).font(.caption).foregroundStyle(RunnerStyle.muted)
          }
          Button("Common.Copy.syncNow.text".localized) { Task { await historySync.sync(context: context, account: account) } }
            .disabled(
              !account.signedIn || !historySync.enabled || health.isSyncing || historySync.isSyncing
                || historySync.changingConsent)
        } footer: {
          Text(
            "SettingsScreen.Copy.onlyRunsAvailableThroughAppleHealthOnThisPhone.text".localized
          ).foregroundStyle(RunnerStyle.muted)
        }
        Section {
          SettingsHeading("Common.Copy.yourData.text".localized)
          NavigationLink("Common.Copy.heartRateZones.text".localized) { ZoneEditor() }.accessibilityIdentifier(
            "settings.zones")
          Button("SettingsScreen.Copy.clearDataFromThisDevice.text".localized, role: .destructive) { clearLocal = true }.disabled(
            health.isSyncing || historySync.isSyncing)
          if account.signedIn {
            Button("Common.Copy.deleteUploadedHistory.text".localized, role: .destructive) { clearCloud = true }.disabled(
              historySync.changingConsent).accessibilityIdentifier("settings.deleteCloudHistory")
            Button("Common.Copy.deleteCloudAccount.text".localized, role: .destructive) { deleteAccount = true }
          }
        }
        Section {
          SettingsHeading("Common.Copy.aboutRunner.text".localized)
          Button("Common.Copy.showIntroduction.text".localized) { showOnboarding = true }
            .accessibilityIdentifier("settings.onboarding")
          Link("Common.Copy.appWebsite.text".localized, destination: ReleaseLinks.website)
          Link("Common.Copy.privacyPolicy.text".localized, destination: ReleaseLinks.privacy)
          Link("Common.Copy.support.text".localized, destination: ReleaseLinks.support)
          Link("Common.Copy.termsOfUse.text".localized, destination: ReleaseLinks.terms)
        }
        Section {
          Text("SettingsScreen.Copy.runner10BuiltForTheLongRun.text".localized).font(.caption).foregroundStyle(
            RunnerStyle.muted)
        }
      }.scrollContentBackground(.hidden).background(RunnerStyle.background)
        .navigationTitle("Common.Copy.settings.text".localized).navigationBarTitleDisplayMode(.inline).toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Common.Copy.done.text".localized) { dismiss() }.accessibilityIdentifier("settings.done")
        }
      }
    }
    .confirmationDialog(
      "SettingsScreen.Copy.clearLocalWorkoutsAndReports.text".localized, isPresented: $clearLocal, titleVisibility: .visible
    ) {
      Button("Common.Copy.clearLocalData.text".localized, role: .destructive) {
        coachAI.revokeAndDelete()
        chat.clearLocalData()
        chatProfile.clearLocalData()
        if let uid = account.userID { APIClient.scheduleChatDataDeletion(uid: uid) }
        do {
          historySync.pauseOnDevice()
          try context.delete(model: ChatMessage.self)
          try context.delete(model: ChatConversation.self)
          try context.delete(model: RecordedRun.self)
          try context.delete(model: HealthMeasurement.self)
          try context.delete(model: HealthCheckpoint.self)
          try context.delete(model: CloudSyncCheckpoint.self)
          try context.delete(model: DeletedHealthRecord.self)
          try context.save()
          try coachPlan.clear()
          training.clear()
          health.didRequestAccess = false
          AppRuntime.defaults.set(false, forKey: "healthRequested")
        } catch { targetError = "SettingsScreen.Copy.localDataCouldNotBeCleared.text".localized }
      }
    } message: {
      Text(
        "SettingsScreen.Copy.thisDoesNotDeleteWorkoutsFromAppleHealthYou.text".localized
      )
    }
    .manageSubscriptionsSheet(isPresented: $manage)
    .fullScreenCover(isPresented: $showPlans) { ProPaywall() }
    .fullScreenCover(isPresented: $showOnboarding) { OnboardingView { showOnboarding = false } }
    .onChange(of: pro.ownerID) { _, _ in chatSettingsSheet = nil }
    .sheet(item: $chatSettingsSheet) { sheet in
      switch sheet.page {
      case .profile:
        ChatProfileSetupView(initialProfile: chatProfile.profile) { profile in
          guard sheet.owner == pro.ownerID, sheet.owner == chatProfile.userID else { return }
          chatProfile.save(profile: profile)
          account.adultConfirmed = true
          AppRuntime.defaults.set(true, forKey: "adultConfirmed")
          if chatProfile.isReady { chatSettingsSheet = nil }
          else { showChatSettings(.consent) }
        } onCancel: { chatSettingsSheet = nil }
      case .consent:
        ChatConsentView {
          guard sheet.owner == pro.ownerID, sheet.owner == chatProfile.userID else { return }
          chatProfile.acceptConsent()
          account.adultConfirmed = true
          AppRuntime.defaults.set(true, forKey: "adultConfirmed")
          chatSettingsSheet = nil
        } onCancel: { chatSettingsSheet = nil }
      }
    }
    .confirmationDialog(
      "SettingsScreen.Copy.deleteUploadedHistoryAndRoutes.text".localized, isPresented: $clearCloud, titleVisibility: .visible
    ) {
      Button("Common.Copy.deleteUploadedHistory.text".localized, role: .destructive) {
        Task { await historySync.clear(context: context) }
      }.accessibilityIdentifier("settings.confirmDeleteCloudHistory")
    } message: {
      Text(
        "SettingsScreen.Copy.deleteUploadedHistoryDetail.text".localized
      )
    }
    .sheet(isPresented: $deleteAccount) {
      VStack(spacing: 24) {
        Text("SettingsScreen.Copy.deleteYourCloudAccount.text".localized).font(.title2.bold())
        Text(
          "SettingsScreen.Copy.deleteCloudAccountDetail.text".localized
        ).multilineTextAlignment(.center)
        SignInWithAppleButton(
          .continue, onRequest: { account.prepare($0, deleting: true) },
          onCompletion: { result in
            Task {
              await account.finish(result)
              if account.deletedUserID != nil { deleteAccount = false }
            }
          }
        ).signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black).frame(height: 50)
          .disabled(account.isWorking)
        if account.isWorking { ProgressView() }
        if let message = account.message { Text(message).font(.footnote) }
        Button("Common.Copy.cancel.text".localized) { deleteAccount = false }.disabled(account.isWorking)
      }.padding(28).presentationDetents([.medium])
        .interactiveDismissDisabled(account.isWorking)
    }
  }

}

private struct SettingsHeading: View {
  let title: String
  init(_ title: String) { self.title = title }
  var body: some View {
    Text(title).font(.headline).foregroundStyle(Color(uiColor: .label))
      .fixedSize(horizontal: false, vertical: true)
      .accessibilityAddTraits(.isHeader).listRowSeparator(.hidden)
  }
}

private struct ChatSettingsSheet: Identifiable {
  enum Page { case profile, consent }
  let id = UUID()
  let page: Page
  let owner: String
}
