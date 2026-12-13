import RunCore
import SwiftUI

struct CoachRunReviewCard: View {
  let session: CoachSession
  let snapshot: RunAnalyticsSnapshot
  let units: UnitSystem
  @EnvironmentObject private var store: CoachPlanStore
  @State private var choosingRun = false
  @State private var error: String?

  var body: some View {
    if let state = store.state, !state.skipped.contains(session.id) {
      content(links: state.reviews ?? CoachRunLinks())
    }
  }

  private func content(links: CoachRunLinks) -> some View {
    let link = links.sessions[session.id]
    let recording = link.flatMap { CoachRunMatcher.availableLink($0, state: links, snapshot: snapshot) }
    let review = recording.flatMap { CoachSessionReview(session: session, link: $0, snapshot: snapshot) }
    return VStack(alignment: .leading, spacing: 12) {
      if let review {
        Label(coachText("review.title"), systemImage: "checkmark.circle")
          .font(.headline)
          .accessibilityIdentifier("coach.review.complete")
        Text(review.workoutDate.formatted(date: .abbreviated, time: .omitted))
          .font(.subheadline)
          .foregroundStyle(RunnerStyle.muted)
        reviewMetrics(review)
        effortPicker(review.checkedInEffort)
        if let recorded = review.recordedEffort, review.checkedInEffort == nil {
          LabeledContent(coachText("review.recordedEffort"), value: recorded.formatted())
            .font(.subheadline)
        }
      } else if link != nil {
        Text(coachText("review.linkedUnavailable"))
          .font(.subheadline)
          .foregroundStyle(RunnerStyle.muted)
      } else if links.needsReview(sessionID: session.id) {
        Text(coachText("review.ambiguous"))
          .font(.subheadline)
          .accessibilityIdentifier("coach.review.ambiguous")
      }
      ViewThatFits(in: .horizontal) {
        HStack { linkActions(link) }
        VStack(alignment: .leading) { linkActions(link) }
      }
      .buttonStyle(RunnerSecondaryButtonStyle())
      if let error {
        Text(error).font(.footnote).foregroundStyle(RunnerStyle.muted)
      }
    }
    .sheet(isPresented: $choosingRun) {
      runPicker(links: links, existing: recording?.runID)
    }
  }

  @ViewBuilder private func linkActions(_ link: CoachRunLink?) -> some View {
    Button(coachText(link == nil ? "review.link" : "review.changeLink")) {
      choosingRun = true
    }
    .accessibilityIdentifier("coach.review.link")
    if link != nil {
      Button(coachText("review.unlink")) {
        perform { try store.unlinkRun(sessionID: session.id) }
      }
      .accessibilityIdentifier("coach.review.unlink")
    }
  }

  private func reviewMetrics(_ review: CoachSessionReview) -> some View {
    VStack(alignment: .leading, spacing: 8) {
      if let minutes = review.plannedMinutes {
        LabeledContent(coachText("review.plannedTime"), value: UnitSystem.duration(Double(minutes) * 60))
      }
      if let meters = review.plannedDistanceMeters {
        LabeledContent(coachText("review.plannedDistance"), value: distance(Double(meters)))
      }
      if let minutes = review.actualMovingMinutes {
        LabeledContent(coachText("review.actualTime"), value: UnitSystem.duration(minutes * 60))
      }
      if let meters = review.actualDistanceMeters {
        LabeledContent(coachText("review.actualDistance"), value: distance(meters))
      }
      if let pace = review.averagePaceSecondsPerKm {
        LabeledContent(coachText("review.actualPace"), value: units.pace(pace) + " /" + units.distanceUnit)
      }
      Text(coachText("review.wholeRun"))
        .font(.footnote)
        .foregroundStyle(RunnerStyle.muted)
    }
    .font(.subheadline)
  }

  private func effortPicker(_ effort: Int?) -> some View {
    Picker(coachText("review.effort"), selection: Binding<Int?>(
      get: { effort }, set: { updated in perform { try store.recordEffort(updated, sessionID: session.id) } }
    )) {
      Text(coachText("review.effortNone")).tag(nil as Int?)
      ForEach(1...10, id: \.self) { value in Text(value.formatted()).tag(Optional(value)) }
    }
    .pickerStyle(.menu)
    .accessibilityIdentifier("coach.review.effort")
  }

  private func runPicker(links: CoachRunLinks, existing: UUID?) -> some View {
    let available = CoachRunMatcher.manualCandidates(
      for: session.id, state: links, snapshot: snapshot, now: AppRuntime.now)
    return NavigationStack {
      Group {
        if available.isEmpty {
          ContentUnavailableView(coachText("review.noRuns"), systemImage: "figure.run")
        } else {
          List(available) { run in
            Button {
              perform { try store.linkRun(run.id, sessionID: session.id, snapshot: snapshot) }
              if error == nil { choosingRun = false }
            } label: {
              HStack {
                VStack(alignment: .leading, spacing: 4) {
                  Text(run.start.formatted(date: .abbreviated, time: .shortened))
                  Text(run.source).font(.subheadline).foregroundStyle(RunnerStyle.muted)
                }
                Spacer()
                if run.id == existing { Image(systemName: "checkmark").accessibilityHidden(true) }
              }
            }
            .accessibilityIdentifier("coach.review.run.\(run.id.uuidString)")
          }
        }
      }
      .navigationTitle(coachText("review.chooseRun"))
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Common.Copy.cancel.text".localized) { choosingRun = false }
        }
      }
      .safeAreaInset(edge: .bottom) {
        if let error { Text(error).font(.footnote).padding(12) }
      }
    }
  }

  private func perform(_ action: () throws -> Void) {
    do {
      try action()
      error = nil
    } catch {
      self.error = error.localizedDescription
    }
  }

  private func distance(_ meters: Double) -> String {
    units.distance(meters) + " " + units.distanceUnit
  }
}
