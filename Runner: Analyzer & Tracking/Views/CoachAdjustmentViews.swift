import RunCore
import SwiftUI

struct CoachWeekRecapSection: View {
  let recap: CoachWeekRecap

  var body: some View {
    Section(coachText("recap.title")) {
      LabeledContent(coachText("plan.week"), value: recap.week.formatted())
      LabeledContent(coachText("recap.planned"), value: recap.plannedCount.formatted())
      LabeledContent(coachText("recap.linked"), value: recap.linkedCount.formatted())
      if recap.duplicateLinkCount > 0 {
        Text(coachText("recap.duplicateRecordings")).font(.footnote).foregroundStyle(.secondary)
      }
      LabeledContent(coachText("recap.skipped"), value: recap.skippedCount.formatted())
      if recap.restCount > 0 {
        LabeledContent(coachText("recap.rest"), value: recap.restCount.formatted())
      }
      LabeledContent(coachText("recap.awaiting"), value: recap.awaitingMatchCount.formatted())
      if let minutes = recap.actualMovingMinutes {
        LabeledContent(coachText("recap.recordedTime"), value: UnitSystem.duration(minutes * 60))
      }
      if let change = recap.paceChangePercent {
        LabeledContent(coachText("recap.comparableRuns"), value: recap.comparableRunCount.formatted())
        let percentage = (abs(change) / 100).formatted(.percent.precision(.fractionLength(1)))
        let direction = change < 0 ? "recap.faster" : "recap.slower"
        let summary = abs(change) < 0.05
          ? coachText("recap.same") : String(format: coachText(direction), percentage)
        Text(summary)
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
    }
    .accessibilityIdentifier("coach.recap")
  }
}

struct CoachAdjustmentSection: View {
  let adjustment: CoachAdjustment
  let calendar: Calendar
  @EnvironmentObject private var store: CoachPlanStore
  @State private var preview: CoachPlanPreview?
  @State private var reviewing = false
  @State private var error: String?

  var body: some View {
    Section(coachText("adjustment.title")) {
      Text(reason).font(.subheadline)
      Button(coachText("adjustment.review")) {
        do {
          preview = try store.preview(adjustment)
          reviewing = true
          error = nil
        } catch { self.error = error.localizedDescription }
      }
      .accessibilityIdentifier("coach.adjustment.review")
      if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
    }
    .sheet(isPresented: $reviewing) {
      NavigationStack {
        if let preview {
          Form {
            Section(coachText("adjustment.reason")) { Text(reason) }
            CoachEditComparison(preview: preview, calendar: calendar)
            Section {
              Button(coachText("session.apply")) {
                do {
                  try store.apply(preview)
                  reviewing = false
                  error = nil
                } catch { self.error = error.localizedDescription }
              }
              .accessibilityIdentifier("coach.adjustment.apply")
              if let error { Text(error).font(.footnote).foregroundStyle(.secondary) }
            }
          }
          .navigationTitle(coachText("adjustment.title"))
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
            ToolbarItem(placement: .cancellationAction) {
              Button(coachText("action.cancel")) { reviewing = false }
            }
          }
        }
      }
    }
  }

  private var reason: String {
    switch adjustment.evidence {
    case .skipped(let date):
      String(format: coachText("adjustment.skipped"), coachDate(date, calendar: calendar))
    case .highEffort(let date, let score):
      String(format: coachText("adjustment.highEffort"), coachDate(date, calendar: calendar), score)
    }
  }
}
