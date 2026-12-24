import RunCore
import SwiftData
import SwiftUI
import UIKit

struct ChatScreen: View {
  let rows: [RecordedRun]
  let units: UnitSystem
  @Environment(\.modelContext) private var context
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.dynamicTypeSize) private var typeSize
  @EnvironmentObject private var analytics: AnalyticsStore
  @EnvironmentObject private var health: HealthKitManager
  @EnvironmentObject private var historySync: HistorySyncManager
  @EnvironmentObject private var trainingSettings: TrainingSettings
  @EnvironmentObject private var chat: ChatModel
  @EnvironmentObject private var account: AccountManager
  @EnvironmentObject private var pro: ProStore
  @EnvironmentObject private var profileStore: ChatProfileStore
  @State private var setupSheet: ChatSetupSheet?
  @State private var isVisible = false
  @FocusState private var composerFocused: Bool
  @State private var showingHistory = false
  @State private var showingWorkouts = false
  @State private var followingLatest = true
  @State private var interactingWithTranscript = false
  @State private var announcedReply: UUID?
  @State private var copiedMessage: UUID?
  @State private var copiedText: String?
  private let bottomAnchor = "chat.bottom"

  private var ready: Bool { analytics.isCurrent(payloads: rows.map(\.payload)) }
  // A saved conversation can intentionally have no attachment even after runs
  // arrive. Only a new live session with an empty workout library needs this hint.
  private var emptySession: Bool {
    chat.isLive && chat.conversation == nil && chat.selectedContext == nil && rows.isEmpty
  }
  private var checkingWorkouts: Bool {
    !ready || historySync.isSyncing || health.isSyncing ||
      (health.isHealthDataAvailable && health.didRequestAccess && !health.hasFinishedInitialSync)
  }
  private var showImportNotice: Bool {
    emptySession && !checkingWorkouts && analytics.snapshot.runs.isEmpty
  }
  private var runContext: ChatRunContext? {
    if chat.conversation != nil { return chat.currentContext }
    if let selected = chat.selectedContext {
      guard ready, let id = selected.runID,
        let enriched = ChatRunContext.make(snapshot: analytics.snapshot, runID: id,
          units: selected.units, zones: trainingSettings.preferences.zones) else { return selected }
      return enriched.preservingWorkoutZones(from: selected)
    }
    guard ready, !chat.isLive || !analytics.snapshot.runs.isEmpty else { return nil }
    return ChatRunContext.make(snapshot: analytics.snapshot, units: units, zones: trainingSettings.preferences.zones)
  }
  private var attachmentRefreshID: String {
    let attached = chat.currentContext ?? chat.selectedContext
    let run = analytics.snapshot.runs.first { $0.id == attached?.runID }
    return "\(chat.conversation?.id.uuidString ?? "")-\(attached?.runID?.uuidString ?? "")-\(ready)-\(chat.hasSessionAccess)-\(chat.isGenerating)-\(analytics.revision)-\(run?.importedAt.timeIntervalSince1970 ?? 0)"
  }
  private func upgradeLegacyAttachment() {
    guard ready, let attached = chat.currentContext ?? chat.selectedContext, let id = attached.runID,
      let enriched = ChatRunContext.make(snapshot: analytics.snapshot, runID: id,
        units: attached.units, zones: trainingSettings.preferences.zones) else { return }
    if chat.conversation == nil { chat.upgradeSelectedWorkout(enriched) }
    else { chat.upgradeAttachedWorkout(enriched) }
  }
  private var copiedMessageText: String? {
    guard let copiedMessage else { return nil }
    return chat.messages.first(where: { $0.id == copiedMessage })?.text
  }
  private var canSend: Bool {
    !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !chat.isGenerating && !chat.isReadOnly
      && (chat.isLive ? chat.hasSessionAccess && (ready || chat.conversation != nil) : runContext != nil)
  }
  private var motionReduced: Bool {
    #if DEBUG
      reduceMotion || ProcessInfo.processInfo.environment["RUNNER_CHAT_REDUCE_MOTION"] == "1"
    #else
      reduceMotion
    #endif
  }

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 28) {
          if chat.messages.isEmpty {
            Group {
              if showImportNotice { importNotice }
              else { introduction }
            }.id("chat.welcome")
          }
          if chat.isLive && !chat.hasSessionAccess && !chat.isReadOnly { accessGate }
          else if !showImportNotice { contextCard }
          ForEach(chat.messages) { message in
            messageRow(message)
              .id(message.id)
              .transition(motionReduced ? .identity : .opacity)
          }
          if let error = chat.error {
            Label(error, systemImage: "exclamationmark.circle")
              .font(.footnote).foregroundStyle(RunnerStyle.muted)
              .fixedSize(horizontal: false, vertical: true)
              .accessibilityIdentifier("chat.error")
          }
          Color.clear.frame(height: 1).id(bottomAnchor).accessibilityHidden(true)
        }
        .frame(maxWidth: 760, alignment: .leading)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
        .animation(motionReduced ? nil : .easeOut(duration: 0.18), value: chat.messages.count)
      }
      .accessibilityIdentifier("chat.transcript")
      .scrollDismissesKeyboard(.interactively)
      .onScrollPhaseChange { _, phase in
        interactingWithTranscript = phase == .tracking || phase == .interacting || phase == .decelerating
      }
      .onScrollGeometryChange(for: ChatScrollMetrics.self) { geometry in
        ChatScrollMetrics(
          offsetY: geometry.contentOffset.y,
          distanceToEnd: max(0, geometry.contentSize.height - geometry.visibleRect.maxY))
      } action: { _, metrics in
        // Observe movement, not just a near-bottom Boolean: dragging can begin while
        // already outside the threshold after streamed content changes its height.
        if interactingWithTranscript || metrics.nearBottom { followingLatest = metrics.nearBottom }
      }
      .overlay(alignment: .bottomTrailing) {
        if !followingLatest && !chat.messages.isEmpty {
          Button {
            followingLatest = true
            scrollToLatest(proxy, animated: true)
          } label: {
            Label("Chat.jumpLatest".localized, systemImage: "arrow.down")
              .font(.subheadline.weight(.semibold)).padding(.horizontal, 14).frame(minHeight: 44)
              .foregroundStyle(RunnerStyle.primary)
              .background(RunnerStyle.elevated, in: Capsule())
              .overlay(Capsule().stroke(RunnerStyle.border))
          }
          .buttonStyle(.plain).padding(16)
          .accessibilityIdentifier("chat.jumpLatest")
        }
      }
      .onChange(of: chat.messages.last?.text) { _, _ in
        if followingLatest { scrollToLatest(proxy) }
      }
      .onChange(of: chat.messages.last?.statusRaw) { _, _ in
        guard followingLatest else { return }
        Task { @MainActor in
          await Task.yield()
          guard followingLatest else { return }
          scrollToLatest(proxy)
        }
      }
      .onChange(of: copiedMessageText) { _, text in
        if text != copiedText {
          copiedMessage = nil
          copiedText = nil
        }
      }
      .onChange(of: chat.messages.count) { _, count in
        if followingLatest && count > 0 { scrollToLatest(proxy) }
      }
      .onChange(of: chat.conversation?.id) { _, _ in
        followingLatest = true
        Task { @MainActor in
          await Task.yield()
          if chat.conversation == nil { proxy.scrollTo("chat.welcome", anchor: .top) }
          else { scrollToLatest(proxy) }
        }
      }
      .onChange(of: composerFocused) { _, focused in
        if focused && followingLatest { scrollToLatest(proxy) }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) {
        if chat.isReadOnly {
          VStack(spacing: 10) {
            Text((chat.conversation?.modeRaw == "legacyDemo" ? "Chat.legacy.body" : "Chat.legacy.accountBody").localized)
              .font(.footnote).foregroundStyle(RunnerStyle.muted)
            Button("Chat.legacy.new".localized) { chat.newChat(); synchronizeSession(presentSetup: true) }
              .buttonStyle(RunnerPrimaryButtonStyle()).accessibilityIdentifier("chat.legacy.new")
          }.padding(20).frame(maxWidth: .infinity).background(RunnerStyle.background)
        } else if !chat.isLive || chat.hasSessionAccess { composer }
      }
    }
    .background(RunnerStyle.background)
    .navigationTitle("Chat.title".localized)
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarLeading) {
        Button {
          composerFocused = false
          showingHistory = true
        } label: { Image(systemName: "clock.arrow.circlepath") }
        .accessibilityLabel("Chat.history.title".localized)
        .accessibilityIdentifier("chat.history")
      }
      ToolbarItem(placement: .principal) {
        HStack(spacing: 8) {
          Text("Chat.title".localized).font(.headline)
          if !chat.isLive || chat.isReadOnly {
            let saved = chat.conversation?.modeRaw == "legacyDemo" ? "Chat.legacy.label" : "Chat.legacy.account"
            Text((chat.isReadOnly ? saved : "Chat.demo").localized)
              .font(.caption2.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 4)
              .foregroundStyle(RunnerStyle.accent)
              .background(RunnerStyle.accent.opacity(0.12), in: Capsule())
          }
        }.accessibilityElement(children: .combine)
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          composerFocused = false
          showingWorkouts = true
        } label: { Image(systemName: "figure.run.circle") }
        .disabled(!ready || (chat.isLive && !chat.hasSessionAccess))
        .accessibilityLabel("Chat.workouts.choose".localized)
        .accessibilityIdentifier("chat.workouts")
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          composerFocused = false
          chat.newChat()
          synchronizeSession(presentSetup: true)
        } label: { Image(systemName: "square.and.pencil") }
        .accessibilityLabel("Chat.new".localized)
        .accessibilityIdentifier("chat.new")
      }
    }
    .sheet(isPresented: $showingHistory) { ChatHistorySheet() }
    .sheet(isPresented: $showingWorkouts) {
      ChatWorkoutPickerSheet(runs: analytics.snapshot.runs, units: units, selectedID: runContext?.runID) { runID in
        guard ready, let selected = ChatRunContext.make(snapshot: analytics.snapshot, runID: runID,
          units: units, zones: trainingSettings.preferences.zones) else { return }
        chat.newChat(context: selected)
        followingLatest = true
        showingWorkouts = false
      }
    }
    .sheet(item: $setupSheet) { sheet in
      switch sheet {
      case .profile:
        ChatProfileSetupView(initialProfile: profileStore.profile) { profile in
          guard profile.isValid, pro.isPro, let owner = pro.ownerID, profileStore.userID == owner else { return }
          profileStore.save(profile: profile)
          account.adultConfirmed = true
          AppRuntime.defaults.set(true, forKey: "adultConfirmed")
          synchronizeSession(presentSetup: false)
          setupSheet = profileStore.isReady ? nil : .consent
        } onCancel: { setupSheet = nil }
      case .consent:
        ChatConsentView {
          guard pro.isPro, let owner = pro.ownerID, profileStore.userID == owner else { return }
          guard profileStore.profile?.isValid == true else { setupSheet = .profile; return }
          account.adultConfirmed = true
          AppRuntime.defaults.set(true, forKey: "adultConfirmed")
          profileStore.acceptConsent()
          synchronizeSession(presentSetup: false)
          setupSheet = nil
        } onCancel: { setupSheet = nil }
      }
    }
    .task { chat.configure(context: context); synchronizeSession(presentSetup: false) }
    .task(id: attachmentRefreshID) { upgradeLegacyAttachment() }
    .onAppear { isVisible = true; synchronizeSession(presentSetup: true) }
    .onChange(of: account.userID) { _, _ in synchronizeSession(presentSetup: isVisible) }
    .onChange(of: account.signedIn) { _, _ in synchronizeSession(presentSetup: isVisible) }
    .onChange(of: pro.ownerID) { _, _ in
      setupSheet = nil
      showingWorkouts = false
      showingHistory = false
      synchronizeSession(presentSetup: false)
    }
    .onChange(of: pro.isPro) { _, _ in synchronizeSession(presentSetup: isVisible) }
    .onChange(of: profileStore.profile) { _, _ in synchronizeSession(presentSetup: false) }
    .onChange(of: profileStore.consentVersion) { _, _ in synchronizeSession(presentSetup: false) }
    .onChange(of: scenePhase) { _, phase in
      if phase != .active { chat.stop() }
    }
    .onChange(of: chat.isGenerating) { wasGenerating, generating in
      if wasGenerating && !generating, let reply = chat.messages.last,
        !reply.isUser, reply.status == .completed, announcedReply != reply.id
      {
        announcedReply = reply.id
        UIAccessibility.post(notification: .announcement, argument: "Chat.replyReady".localized)
      }
    }
    .onDisappear { isVisible = false; setupSheet = nil; chat.stop() }
  }

  private func synchronizeSession(presentSetup: Bool) {
    guard chat.isLive else { return }
    chat.bindStore(pro, profileStore: profileStore, legacyUID: account.signedIn ? account.userID : nil)
    guard pro.ownerID != nil, pro.isPro else { setupSheet = nil; return }
    guard presentSetup, setupSheet == nil, !showingHistory, !showingWorkouts, !chat.isReadOnly else { return }
    if profileStore.profile == nil { setupSheet = .profile }
    else if !profileStore.isReady { setupSheet = .consent }
  }

  @ViewBuilder private var accessGate: some View {
    Surface {
      VStack(alignment: .leading, spacing: 16) {
        if pro.ownerID == nil || !pro.isPro || profileStore.isReady {
          Text("Chat.error.verification".localized).font(.subheadline)
          Button("Chat.retry".localized) { Task { await pro.refresh() } }
            .buttonStyle(RunnerSecondaryButtonStyle())
        } else if profileStore.profile == nil {
          Text("Chat.setup.title".localized).font(.headline)
          Text("Chat.setup.body".localized).font(.subheadline).foregroundStyle(RunnerStyle.muted)
          Button("Chat.setup.start".localized) { setupSheet = .profile }
            .buttonStyle(RunnerPrimaryButtonStyle()).accessibilityIdentifier("chat.setup.start")
        } else {
          Text("Chat.consent.title".localized).font(.headline)
          Text("Chat.consent.body".localized).font(.subheadline).foregroundStyle(RunnerStyle.muted)
          Button("Chat.consent.review".localized) { setupSheet = .consent }
            .buttonStyle(RunnerPrimaryButtonStyle()).accessibilityIdentifier("chat.consent.review")
        }
      }.frame(maxWidth: .infinity, alignment: .leading)
    }.accessibilityElement(children: .contain)
      .accessibilityIdentifier("chat.accessGate")
  }

  private var importNotice: some View {
    VStack(alignment: .leading, spacing: 12) {
      VStack(alignment: .leading, spacing: 12) {
        Image(systemName: "figure.run").font(.title2).foregroundStyle(RunnerStyle.accent)
          .frame(width: 48, height: 48)
          .background(RunnerStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
          .accessibilityHidden(true)
        Text("Chat.import.title".localized).font(.title2.bold())
          .fixedSize(horizontal: false, vertical: true)
        Text("Chat.import.body".localized).font(.body).foregroundStyle(RunnerStyle.muted)
          .fixedSize(horizontal: false, vertical: true)
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("chat.importNotice")
      if health.isHealthDataAvailable {
        Button {
          composerFocused = false
          Task {
            if health.didRequestAccess { await health.sync() }
            else { await health.requestAccess() }
          }
        } label: {
          Text((health.didRequestAccess ? "ContentView.Copy.checkForRuns.text"
            : "Common.Copy.connectAppleHealth.text").localized)
            .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
        }.buttonStyle(.plain).foregroundStyle(RunnerStyle.accent)
          .accessibilityIdentifier("chat.importHealth")
        if let status = health.status {
          Text(health.didRequestAccess ? "ContentView.Copy.retryHealthRefresh.text".localized : status)
            .font(.footnote).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
  }

  private var introduction: some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: "sparkles")
        .font(.system(size: 27, weight: .medium)).foregroundStyle(RunnerStyle.accent)
        .frame(width: 58, height: 58)
        .background(RunnerStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 19))
        .accessibilityHidden(true)
      Text("Chat.welcome.title".localized)
        .font(.largeTitle.bold())
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("chat.empty.title")
      Text((chat.isLive ? "Chat.live.welcome" : "Chat.welcome.body").localized)
        .font(.body).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
      if !chat.isLive {
        Label("Chat.demoDisclosure".localized, systemImage: "iphone")
          .font(.caption).foregroundStyle(RunnerStyle.muted)
          .fixedSize(horizontal: false, vertical: true)
      }
    }.padding(.vertical, 12)
  }

  @ViewBuilder private var contextCard: some View {
    if let run = runContext {
      VStack(alignment: .leading, spacing: 10) {
        Button {
          composerFocused = false
          showingWorkouts = true
        } label: {
          Label("Chat.workouts.choose".localized, systemImage: "clock.arrow.circlepath")
            .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
            .fixedSize(horizontal: false, vertical: true)
        }.buttonStyle(.plain).foregroundStyle(RunnerStyle.accent).disabled(!ready || (chat.isLive && !chat.hasSessionAccess))
          .accessibilityIdentifier("chat.context.chooseWorkout")
        ChatWorkoutCard(run: run, shared: chat.isLive && !chat.isReadOnly)
          .id(chat.conversation?.id.uuidString ?? run.runID?.uuidString ?? "chat.sample")
      }
    } else if chat.isLive && (ready || chat.conversation != nil) && !(emptySession && checkingWorkouts) {
      Label("Chat.context.none".localized, systemImage: "figure.run")
        .font(.subheadline).foregroundStyle(RunnerStyle.muted).padding(16)
        .accessibilityIdentifier("chat.context.none")
    } else {
      HStack(spacing: 10) {
        ProgressView().tint(RunnerStyle.accent)
        Text("Chat.contextLoading".localized).font(.subheadline).foregroundStyle(RunnerStyle.muted)
      }.padding(16).accessibilityIdentifier("chat.context.loading")
    }
  }

  private var suggestedPrompts: [ChatPrompt] {
    if emptySession || (chat.isLive && chat.conversation != nil && chat.currentContext == nil) {
      return ChatPrompt.general
    }
    return ChatPrompt.workout
  }

  private var composer: some View {
    VStack(spacing: 0) {
      Rectangle().fill(RunnerStyle.border).frame(height: 0.5)
      VStack(alignment: .leading, spacing: 12) {
        if chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          ScrollView(.horizontal) {
            HStack(spacing: 8) {
              ForEach(suggestedPrompts) { prompt in
                Button {
                  chat.draft = prompt.key.localized
                  composerFocused = true
                } label: {
                  Text(prompt.key.localized).font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .foregroundStyle(RunnerStyle.primary)
                    .background(RunnerStyle.elevated, in: Capsule())
                    .overlay(Capsule().stroke(RunnerStyle.border))
                }.buttonStyle(.plain).accessibilityIdentifier("chat.prompt.\(prompt.id)")
              }
            }.padding(.horizontal, 20)
          }.scrollIndicators(.hidden).accessibilityIdentifier("chat.prompts")
        }
        HStack(alignment: .bottom, spacing: 10) {
          TextField("Chat.composer.placeholder".localized, text: $chat.draft, axis: .vertical)
            .font(.body).lineLimit(1...5).focused($composerFocused)
            .padding(.leading, 16).padding(.vertical, 13)
            .accessibilityLabel("Chat.composer.label".localized)
            .accessibilityIdentifier("chat.composer")
          Button {
            if chat.isGenerating {
              chat.stop()
            } else {
              followingLatest = true
              chat.send(context: runContext)
              composerFocused = false
            }
          } label: {
            Image(systemName: chat.isGenerating ? "stop.fill" : "arrow.up")
              .font(.system(size: 17, weight: .bold)).foregroundStyle(.black)
              .frame(width: 44, height: 44)
              .background(RunnerStyle.accent, in: Circle())
          }
          .buttonStyle(.plain)
          .disabled(!chat.isGenerating && !canSend)
          .opacity(chat.isGenerating || canSend ? 1 : 0.4)
          .accessibilityLabel((chat.isGenerating ? "Chat.stop" : "Chat.send").localized)
          .accessibilityIdentifier(chat.isGenerating ? "chat.stop" : "chat.send")
          .padding(5)
        }
        .background(RunnerStyle.surface, in: RoundedRectangle(cornerRadius: 27))
        .overlay(RoundedRectangle(cornerRadius: 27).stroke(RunnerStyle.border))
        .padding(.horizontal, 20)
        if !composerFocused {
          Text((chat.isLive ? "Chat.live.footer" : "Chat.composer.footer").localized)
            .font(.caption2).foregroundStyle(RunnerStyle.muted)
            .frame(maxWidth: .infinity).multilineTextAlignment(.center)
            .padding(.horizontal, 20)
        }
      }
      .frame(maxWidth: 800).frame(maxWidth: .infinity)
      .padding(.top, 12).padding(.bottom, 10)
    }.background(RunnerStyle.background)
  }

  @ViewBuilder private func messageRow(_ message: ChatMessage) -> some View {
    if message.isUser {
      HStack {
        Spacer(minLength: 40)
        Text(message.text).font(.body).textSelection(.enabled)
          .padding(.horizontal, 17).padding(.vertical, 13)
          .background(RunnerStyle.elevated, in: RoundedRectangle(cornerRadius: 20))
          .accessibilityLabel("Chat.you".localized + ": " + message.text)
          .accessibilityIdentifier("chat.message.user")
      }
    } else {
      VStack(alignment: .leading, spacing: 14) {
        HStack(spacing: 8) {
          Image(systemName: "sparkles").foregroundStyle(RunnerStyle.accent).accessibilityHidden(true)
          Text("Chat.title".localized).font(.subheadline.weight(.semibold))
        }
        if message.status == .preparing || (message.status == .streaming && motionReduced) {
          ChatThinkingIndicator(reduceMotion: motionReduced)
        } else if !message.text.isEmpty {
          Text(markdown(message.text)).font(.body).lineSpacing(5).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(message.status == .streaming)
            .accessibilityIdentifier("chat.response.text")
          if message.status == .streaming {
            Text("Chat.generating".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
              .accessibilityIdentifier("chat.preparing")
          }
        }
        if message.status == .stopped || message.status == .failed {
          Text((message.status == .stopped ? "Chat.stopped" : "Chat.failed").localized)
            .font(.caption).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
        if message.status != .preparing && message.status != .streaming {
          HStack(spacing: 18) {
            if !message.text.isEmpty {
              Button {
                UIPasteboard.general.string = message.text
                copiedText = message.text
                copiedMessage = message.id
              } label: {
                Label((copiedMessage == message.id ? "Chat.copied" : "Chat.copy").localized,
                  systemImage: copiedMessage == message.id ? "checkmark" : "doc.on.doc")
                  .font(.caption).frame(minHeight: 44)
              }.buttonStyle(.plain).accessibilityIdentifier("chat.copy")
            }
            if (message.status == .stopped || message.status == .failed),
              !chat.isReadOnly, chat.hasSessionAccess, message.id == chat.messages.last?.id
            {
              Button { chat.retry() } label: {
                Label("Chat.retry".localized, systemImage: "arrow.clockwise")
                  .font(.caption).frame(minHeight: 44)
              }.buttonStyle(.plain).accessibilityIdentifier("chat.retry")
            }
          }.foregroundStyle(RunnerStyle.muted)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("chat.response")
      .accessibilityValue(message.statusRaw)
    }
  }

  private func markdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
  }

  private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false) {
    if animated && !motionReduced {
      withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomAnchor, anchor: .bottom) }
    } else {
      proxy.scrollTo(bottomAnchor, anchor: .bottom)
    }
  }
}

private enum ChatSetupSheet: String, Identifiable {
  case profile, consent
  var id: String { rawValue }
}

private struct ChatScrollMetrics: Equatable {
  let offsetY: CGFloat
  let distanceToEnd: CGFloat
  var nearBottom: Bool { distanceToEnd <= 90 }
}

private struct ChatPrompt: Identifiable {
  let id: String
  var key: String { "Chat.prompt.\(id)" }
  static let workout = ["performance", "improvements", "takeaways", "pace"].map { ChatPrompt(id: $0) }
  static let general = ["startRunning", "plan5K", "recovery"].map { ChatPrompt(id: $0) }
}

private struct ChatThinkingIndicator: View {
  let reduceMotion: Bool
  @State private var pulsing = false
  var body: some View {
    HStack(spacing: 10) {
      if !reduceMotion {
        HStack(spacing: 4) {
          ForEach(0..<3) { index in
            Circle().fill(RunnerStyle.accent).frame(width: 5, height: 5)
              .opacity(pulsing ? 1 : 0.25)
              .animation(.easeInOut(duration: 0.65).repeatForever(autoreverses: true)
                .delay(Double(index) * 0.15), value: pulsing)
          }
        }.accessibilityHidden(true)
      }
      Text("Chat.preparing".localized).font(.subheadline).foregroundStyle(RunnerStyle.muted)
    }
    .frame(minHeight: 28, alignment: .leading)
    .accessibilityElement(children: .combine).accessibilityIdentifier("chat.preparing")
    .onAppear { if !reduceMotion { pulsing = true } }
  }
}

/// Presented independently from ChatScreen so a former subscriber can access
/// their own saved content without setup sheets, consent, or a live AI request.
struct SavedChatsView: View {
  var body: some View { ChatHistorySheet(readOnly: true) }
}

private struct ChatHistorySheet: View {
  var readOnly = false
  @State private var reading: UUID?
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var chat: ChatModel
  @Query(sort: \ChatConversation.updatedAt, order: .reverse) private var conversations: [ChatConversation]
  @State private var deleting: ChatConversation?
  @State private var showingDelete = false
  private var visibleConversations: [ChatConversation] { conversations.filter(chat.canView) }

  private func renderedPreview(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
  }

  var body: some View {
    NavigationStack {
      Group {
        if visibleConversations.isEmpty {
          ContentUnavailableView("Chat.history.empty.title".localized, systemImage: "bubble.left.and.bubble.right",
            description: Text("Chat.history.empty.body".localized))
        } else {
          List {
            ForEach(visibleConversations) { conversation in
              HStack(spacing: 8) {
                Button {
                  if readOnly { reading = conversation.id }
                  else { chat.select(conversation); dismiss() }
                } label: {
                  VStack(alignment: .leading, spacing: 7) {
                    Text(conversation.title).font(.headline).foregroundStyle(RunnerStyle.primary)
                      .lineLimit(2)
                    if chat.isLive && conversation.modeRaw == "legacyDemo" {
                      Text("Chat.legacy.label".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
                    }
                    Text(conversation.updatedAt.formatted(date: .abbreviated, time: .shortened))
                      .font(.caption).foregroundStyle(RunnerStyle.muted)
                    if let preview = conversation.messages.sorted(by: { $0.position < $1.position }).last,
                      !preview.text.isEmpty
                    {
                      Text(renderedPreview(preview.text)).font(.subheadline).foregroundStyle(RunnerStyle.muted)
                        .lineLimit(2)
                    }
                  }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 5)
                }
                .buttonStyle(.plain).accessibilityIdentifier("chat.history.row")
                .accessibilityValue(conversation.id == chat.conversation?.id ? "Chat.history.current".localized : "")
                if readOnly {
                  Image(systemName: "chevron.right").font(.caption).foregroundStyle(RunnerStyle.muted)
                    .accessibilityHidden(true)
                } else if conversation.id == chat.conversation?.id {
                  Image(systemName: "checkmark.circle.fill").foregroundStyle(RunnerStyle.accent)
                    .accessibilityHidden(true)
                }
                Button(role: .destructive) {
                  deleting = conversation
                  showingDelete = true
                } label: {
                  Image(systemName: "trash").frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).foregroundStyle(RunnerStyle.muted)
                .accessibilityLabel("Chat.history.delete".localized)
                .accessibilityIdentifier("chat.history.delete")
              }
              .listRowBackground(RunnerStyle.surface)
            }
          }.scrollContentBackground(.hidden)
        }
      }
      .background(RunnerStyle.background)
      .safeAreaInset(edge: .top, spacing: 0) {
        if let error = chat.error, !readOnly || error == "Chat.error.storage".localized {
          Label(error, systemImage: "exclamationmark.circle")
            .font(.footnote).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(RunnerStyle.surface)
            .accessibilityIdentifier("chat.history.error")
        }
      }
      .navigationTitle("Chat.history.title".localized).navigationBarTitleDisplayMode(.inline)
      .navigationDestination(item: $reading) { id in
        if let saved = visibleConversations.first(where: { $0.id == id }) {
          SavedTranscript(conversation: saved)
        }
      }
      .onChange(of: visibleConversations.map(\.id)) { _, ids in
        if let reading, !ids.contains(reading) { self.reading = nil }
        if let deleting, !ids.contains(deleting.id) {
          showingDelete = false
          self.deleting = nil
        }
      }
      .toolbar {
        if !readOnly {
          ToolbarItem(placement: .topBarLeading) {
            Button("Chat.new".localized) { chat.newChat(); dismiss() }
              .accessibilityIdentifier("chat.history.new")
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("Common.Copy.done.text".localized) { dismiss() }
            .accessibilityIdentifier("chat.history.done")
        }
      }
      .confirmationDialog("Chat.history.delete.title".localized, isPresented: $showingDelete,
        titleVisibility: .visible)
      {
        Button("Chat.history.delete".localized, role: .destructive) {
          if let deleting { chat.delete(deleting) }
          deleting = nil
        }.accessibilityIdentifier("chat.history.confirmDelete")
        Button("Common.Copy.cancel.text".localized, role: .cancel) { deleting = nil }
      } message: {
        Text("Chat.history.delete.body".localized)
      }
    }.presentationDragIndicator(.visible)
  }
}


private struct SavedTranscript: View {
  let conversation: ChatConversation
  @EnvironmentObject private var chat: ChatModel

  var body: some View {
    ScrollView {
      if chat.canView(conversation) {
        LazyVStack(alignment: .leading, spacing: 22) {
          Label("Chat.history.readOnly".localized, systemImage: "lock")
            .font(.subheadline.weight(.medium)).foregroundStyle(RunnerStyle.muted)
          if let run = conversation.runContext {
            ChatWorkoutCard(run: run, shared: false)
          }
          ForEach(conversation.messages.sorted { $0.position < $1.position }) { message in
            VStack(alignment: .leading, spacing: 7) {
              Text((message.isUser ? "Chat.you" : "Chat.title").localized)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(message.isUser ? RunnerStyle.muted : RunnerStyle.accent)
              if !message.text.isEmpty {
                Text(message.text).textSelection(.enabled)
                  .fixedSize(horizontal: false, vertical: true)
                  .accessibilityIdentifier(message.isUser ? "chat.message.user" : "chat.response.text")
              }
              if !message.isUser && message.status != .completed {
                Text("Chat.stopped".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
              }
            }
          }
        }
        .padding(20)
      }
    }
    .background(RunnerStyle.background)
    .navigationTitle("Chat.history.title".localized)
    .navigationBarTitleDisplayMode(.inline)
    .accessibilityIdentifier("chat.saved.transcript")
  }
}

/// The device's imported workout history. Choosing a row creates a fresh conversation;
/// existing conversations retain their own measured workout attachment and draft.
private struct ChatWorkoutPickerSheet: View {
  let runs: [RunData]
  let units: UnitSystem
  let selectedID: UUID?
  let onSelect: (UUID) -> Void
  @Environment(\.dismiss) private var dismiss
  private var sortedRuns: [RunData] {
    runs.sorted { $0.start != $1.start ? $0.start > $1.start : $0.id.uuidString < $1.id.uuidString }
  }

  var body: some View {
    NavigationStack {
      Group {
        if runs.isEmpty {
          ContentUnavailableView("Chat.workouts.empty.title".localized, systemImage: "figure.run",
            description: Text("Chat.workouts.empty.body".localized))
            .accessibilityIdentifier("chat.workouts.empty")
        } else {
          List {
            Section {
              ForEach(sortedRuns) { run in
                Button { onSelect(run.id) } label: {
                  VStack(alignment: .leading, spacing: 6) {
                    RunListRow(run: run, units: units)
                    HStack(spacing: 8) {
                      Text(run.start.formatted(date: .omitted, time: .shortened))
                      if run.id == selectedID {
                        Label("Chat.workouts.current".localized, systemImage: "checkmark.circle.fill")
                      }
                    }.font(.caption).foregroundStyle(RunnerStyle.muted)
                      .fixedSize(horizontal: false, vertical: true)
                  }.padding(.vertical, 4).contentShape(Rectangle())
                }.buttonStyle(.plain)
                  .listRowBackground(RunnerStyle.surface)
                  .accessibilityIdentifier("chat.workouts.run.\(run.id.uuidString)")
              }
            } header: {
              Text("Chat.workouts.body".localized).textCase(nil)
                .fixedSize(horizontal: false, vertical: true)
            }
          }.scrollContentBackground(.hidden)
            .accessibilityIdentifier("chat.workouts.list")
        }
      }
      .background(RunnerStyle.background)
      .navigationTitle("Chat.workouts.title".localized).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("Common.Copy.cancel.text".localized) { dismiss() }
            .accessibilityIdentifier("chat.workouts.cancel")
        }
      }
    }.presentationDragIndicator(.visible)
  }
}
