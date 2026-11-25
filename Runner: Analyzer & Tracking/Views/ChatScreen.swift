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
  @EnvironmentObject private var chat: ChatModel
  @FocusState private var composerFocused: Bool
  @State private var showingHistory = false
  @State private var followingLatest = true
  @State private var interactingWithTranscript = false
  @State private var announcedReply: UUID?
  @State private var copiedMessage: UUID?
  @State private var copiedText: String?
  private let bottomAnchor = "chat.bottom"

  private var ready: Bool { analytics.isCurrent(payloads: rows.map(\.payload)) }
  private var runContext: ChatRunContext? {
    chat.currentContext ?? (ready ? ChatRunContext.make(snapshot: analytics.snapshot, units: units) : nil)
  }
  private var copiedMessageText: String? {
    guard let copiedMessage else { return nil }
    return chat.messages.first(where: { $0.id == copiedMessage })?.text
  }
  private var canSend: Bool {
    !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !chat.isGenerating && runContext != nil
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
          if chat.messages.isEmpty { introduction }
          contextCard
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
      .onChange(of: chat.messages.count) { _, _ in
        if followingLatest { scrollToLatest(proxy) }
      }
      .onChange(of: chat.conversation?.id) { _, _ in
        followingLatest = true
        Task { @MainActor in
          await Task.yield()
          scrollToLatest(proxy)
        }
      }
      .onChange(of: composerFocused) { _, focused in
        if focused && followingLatest { scrollToLatest(proxy) }
      }
      .safeAreaInset(edge: .bottom, spacing: 0) { composer }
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
          Text("Chat.demo".localized).font(.caption2.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 4)
            .foregroundStyle(RunnerStyle.accent)
            .background(RunnerStyle.accent.opacity(0.12), in: Capsule())
        }.accessibilityElement(children: .combine)
      }
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          composerFocused = false
          chat.newChat()
        } label: { Image(systemName: "square.and.pencil") }
        .accessibilityLabel("Chat.new".localized)
        .accessibilityIdentifier("chat.new")
      }
    }
    .sheet(isPresented: $showingHistory) { ChatHistorySheet() }
    .task { chat.configure(context: context) }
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
    .onDisappear { chat.stop() }
  }

  private var introduction: some View {
    VStack(alignment: .leading, spacing: 16) {
      Image(systemName: "sparkles")
        .font(.system(size: 27, weight: .medium)).foregroundStyle(RunnerStyle.accent)
        .frame(width: 58, height: 58)
        .background(RunnerStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 19))
        .accessibilityHidden(true)
      Text("Chat.welcome.title".localized)
        .font(.system(.largeTitle, weight: .bold).width(.condensed))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader).accessibilityIdentifier("chat.empty.title")
      Text("Chat.welcome.body".localized).font(.body).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
      Label("Chat.demoDisclosure".localized, systemImage: "iphone")
        .font(.caption).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
    }.padding(.vertical, 12)
  }

  @ViewBuilder private var contextCard: some View {
    if let run = runContext {
      Surface {
        VStack(alignment: .leading, spacing: 14) {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: run.isSample ? "sparkles" : "figure.run")
              .foregroundStyle(RunnerStyle.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
              Text(run.sourceLabel).font(.subheadline.weight(.semibold))
              Text(run.isSample ? "Chat.sampleDetail".localized
                : run.date.formatted(date: .abbreviated, time: .omitted))
                .font(.caption).foregroundStyle(RunnerStyle.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
          }
          let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
          layout {
            contextMetric("Chat.metric.distance", value: run.distanceText)
            contextMetric("Chat.metric.duration", value: run.durationText)
            contextMetric("Chat.metric.pace", value: run.paceText)
          }
        }
      }.accessibilityElement(children: .combine).accessibilityIdentifier("chat.context")
    } else {
      HStack(spacing: 10) {
        ProgressView().tint(RunnerStyle.accent)
        Text("Chat.contextLoading".localized).font(.subheadline).foregroundStyle(RunnerStyle.muted)
      }.padding(16).accessibilityIdentifier("chat.context.loading")
    }
  }

  private func contextMetric(_ key: String, value: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(key.localized).font(.caption).foregroundStyle(RunnerStyle.muted)
      Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
        .fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private var composer: some View {
    VStack(spacing: 0) {
      Rectangle().fill(RunnerStyle.border).frame(height: 0.5)
      VStack(alignment: .leading, spacing: 12) {
        if chat.draft.isEmpty {
          ScrollView(.horizontal) {
            HStack(spacing: 8) {
              ForEach(ChatPrompt.all) { prompt in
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
          Text("Chat.composer.footer".localized)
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
              message.id == chat.messages.last?.id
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

private struct ChatScrollMetrics: Equatable {
  let offsetY: CGFloat
  let distanceToEnd: CGFloat
  var nearBottom: Bool { distanceToEnd <= 90 }
}

private struct ChatPrompt: Identifiable {
  let id: String
  var key: String { "Chat.prompt.\(id)" }
  static let all = ["performance", "improvements", "takeaways", "pace"].map { ChatPrompt(id: $0) }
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

private struct ChatHistorySheet: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var chat: ChatModel
  @Query(sort: \ChatConversation.updatedAt, order: .reverse) private var conversations: [ChatConversation]
  @State private var deleting: ChatConversation?
  @State private var showingDelete = false

  private func renderedPreview(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text,
      options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
  }

  var body: some View {
    NavigationStack {
      Group {
        if conversations.isEmpty {
          ContentUnavailableView("Chat.history.empty.title".localized, systemImage: "bubble.left.and.bubble.right",
            description: Text("Chat.history.empty.body".localized))
        } else {
          List {
            ForEach(conversations) { conversation in
              HStack(spacing: 8) {
                Button {
                  chat.select(conversation)
                  dismiss()
                } label: {
                  VStack(alignment: .leading, spacing: 7) {
                    Text(conversation.title).font(.headline).foregroundStyle(RunnerStyle.primary)
                      .lineLimit(2)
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
                if conversation.id == chat.conversation?.id {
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
        if let error = chat.error {
          Label(error, systemImage: "exclamationmark.circle")
            .font(.footnote).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(RunnerStyle.surface)
            .accessibilityIdentifier("chat.history.error")
        }
      }
      .navigationTitle("Chat.history.title".localized).navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button("Chat.new".localized) { chat.newChat(); dismiss() }
            .accessibilityIdentifier("chat.history.new")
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
