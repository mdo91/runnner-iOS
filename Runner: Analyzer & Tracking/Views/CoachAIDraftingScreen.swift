import RunCore
import SwiftUI

struct CoachAIDraftingScreen: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var model: CoachAIModel
  @EnvironmentObject private var store: CoachPlanStore
  @EnvironmentObject private var analytics: AnalyticsStore
  @State private var message = ""
  @State private var review: RequestReview?
  @State private var approvedSharing = false
  @State private var adult = false
  @State private var setup: DraftSetup?
  @State private var editPreview: CoachPlanPreview?
  @State private var hint: String?

  private struct DraftSetup: Identifiable {
    let values: CoachSetupValues
    var id = UUID()
  }

  private struct RequestReview {
    enum Action: Equatable { case send, retry, replace }
    let request: CoachAIRequest
    let action: Action
  }

  var body: some View {
    Form {
      if let review {
        disclosure(review)
      } else if let preview = editPreview, let plan = store.state?.plan {
        CoachEditComparison(preview: preview, calendar: coachCalendar(for: plan))
        Section {
          Button(coachText("session.apply")) {
            do {
              guard model.consentGranted else { throw CoachAIError.consentRequired }
              try store.apply(preview)
              dismiss()
            } catch {
              hint = error.localizedDescription
              editPreview = nil
            }
          }.accessibilityIdentifier("coach.ai.apply")
          Button(coachText("action.back")) { editPreview = nil }
        }
      } else {
        Section {
          Text(coachAIText("composer.intro")).font(.footnote)
          TextEditor(text: $message)
            .frame(minHeight: 115)
            .accessibilityLabel(coachAIText("composer.label"))
            .accessibilityIdentifier("coach.ai.message")
          Button(coachAIText(model.retryAction == nil ? "composer.review" : "composer.reviewNew")) {
            hint = nil
            adult = false
            approvedSharing = false
            guard let request = CoachAIRequest(message: message, language: .current) else {
              hint = coachAIText("error.message")
              return
            }
            review = RequestReview(request: request, action: model.retryAction == nil ? .send : .replace)
          }
          .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.working
            || model.pendingDeletion)
          .accessibilityIdentifier("coach.ai.review")
          if model.working { ProgressView(coachAIText("composer.working")) }
        }
        if let request = model.retryableRequest {
          Section {
            Button(coachAIText("composer.reviewRetry")) {
              hint = nil
              review = RequestReview(request: request, action: .retry)
            }
            .accessibilityIdentifier("coach.ai.reviewRetry")
          } footer: {
            Text(coachAIText("composer.retryDetail"))
          }
        }
        if let result = model.result { responseSection(result) }
      }
      if let error = hint ?? model.error {
        Section { Text(verbatim: error).foregroundStyle(.red) }
      }
      if model.pendingDeletion {
        Section { Text(coachAIText("error.pendingDeletion")) }
      }
    }
    .navigationTitle(coachAIText(review == nil ? "title" : "consent.title"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) {
        Button(coachText("action.cancel")) {
          if review != nil { review = nil }
          else { dismiss() }
        }
      }
    }
    .sheet(item: $setup) { draft in
      NavigationStack { CoachPlanSetup(suggested: baseline, initial: draft.values) }
    }
    .onChange(of: model.consentGranted) { _, granted in
      if !granted { message = ""; review = nil; setup = nil; editPreview = nil; hint = nil }
    }
  }

  private var baseline: CoachBaseline? {
    CoachPlanEngine.suggestBaseline(
      from: CoachRunMatcher.distinctRuns(analytics.snapshot.runs, snapshot: analytics.snapshot),
      now: AppRuntime.now, calendar: AppRuntime.calendar)
  }

  @ViewBuilder private func disclosure(_ review: RequestReview) -> some View {
    Section(coachAIText("consent.shareTitle")) {
      Text(coachAIText("consent.details"))
    }
    Section(coachAIText("consent.exactText")) {
      Text(verbatim: review.request.message).textSelection(.enabled)
        .accessibilityIdentifier("coach.ai.disclosureText")
    }
    if !model.consentGranted {
      Section {
        Toggle(coachAIText("consent.adult"), isOn: $adult)
          .accessibilityIdentifier("coach.ai.adult")
        Toggle(coachAIText("consent.allow"), isOn: $approvedSharing)
          .accessibilityIdentifier("coach.ai.allow")
      }
    }
    Section {
      if review.action == .replace { Text(coachAIText("consent.newRequestQuota")).font(.footnote) }
      Button(coachAIText(sendKey(review.action))) {
        if review.action == .retry {
          model.retry()
        } else {
          model.submit(
            review.request, revision: CoachAIPlanRevision(store.state?.plan),
            allowNewConsent: adult && approvedSharing, confirmedNewRequest: review.action == .replace)
        }
        self.review = nil
      }
      .disabled((!model.consentGranted && !(adult && approvedSharing)) || model.pendingDeletion || model.working)
      .accessibilityIdentifier("coach.ai.send")
    }
  }

  private func sendKey(_ action: RequestReview.Action) -> String {
    switch action {
    case .send: "consent.send"
    case .retry: "consent.retry"
    case .replace: "consent.sendNew"
    }
  }

  @ViewBuilder private func responseSection(_ result: CoachAIModel.Result) -> some View {
    Section(coachAIText("draft.title")) {
      if result.revision != CoachAIPlanRevision(store.state?.plan) {
        Text(coachAIText("error.stale"))
      } else {
        switch result.intent {
        case .create(let input):
          Text(coachAIText("draft.createDetail"))
          Button(coachAIText("draft.reviewSetup")) {
            handle {
              guard store.state == nil else { throw CoachAIError.invalidDraft }
              guard let values = try CoachAIDraftResolver.setup(input, calendar: AppRuntime.calendar) else {
                hint = coachAIText("draft.missingDistance")
                return
              }
              setup = DraftSetup(values: values)
            }
          }.accessibilityIdentifier("coach.ai.reviewSetup")
        case .edit(let input):
          Button(coachAIText("draft.previewEdit")) {
            handle {
              guard let state = store.state else { throw CoachAIError.invalidDraft }
              let edit = try CoachAIDraftResolver.edit(input, state: state, expected: result.revision, now: result.submittedAt)
              editPreview = try store.preview(edit)
            }
          }.accessibilityIdentifier("coach.ai.previewEdit")
        case .clarify(let question):
          Text(verbatim: question)
        }
      }
    }
  }

  private func handle(_ action: () throws -> Void) {
    hint = nil
    do {
      guard model.consentGranted else { throw CoachAIError.consentRequired }
      try action()
    } catch { hint = error.localizedDescription }
  }
}

struct CoachAISettingsSection: View {
  @EnvironmentObject private var model: CoachAIModel
  @State private var confirm = false

  var body: some View {
    if model.configured || model.hasGuest || model.consentGranted || model.pendingDeletion {
      Section(coachAIText("settings.title")) {
        if model.pendingDeletion {
          Text(coachAIText("settings.deletionPending")).font(.footnote)
          Button(coachAIText("settings.retryDeletion")) { Task { await model.flushDeletion() } }
            .disabled(model.clearing)
        } else if model.consentGranted || model.hasGuest {
          Button(coachAIText("settings.delete"), role: .destructive) { confirm = true }
            .accessibilityIdentifier("coach.ai.delete")
        } else {
          Text(coachAIText("settings.off")).font(.footnote)
        }
      }
      .confirmationDialog(coachAIText("settings.confirm"), isPresented: $confirm, titleVisibility: .visible) {
        Button(coachAIText("settings.delete"), role: .destructive) { model.revokeAndDelete() }
      }
    }
  }
}
