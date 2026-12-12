import RunCore
import SwiftUI

struct CoachSessionRow: View {
  let session: CoachSession
  let calendar: Calendar
  var disposition: CoachSessionDisposition?
  var showSteps = false

  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      Text(coachText("session.\(session.kind.rawValue)")).font(.headline)
      Text(coachDate(session.date, calendar: calendar)).font(.subheadline)
      if let disposition {
        Text(coachText("session.\(disposition.rawValue)")).foregroundStyle(.secondary)
      } else if let minutes = session.plannedMinutes {
        Text(String(format: coachText("format.minutes"), minutes)).foregroundStyle(.secondary)
      } else if let meters = session.plannedDistanceMeters {
        Text(coachDistance(meters)).foregroundStyle(.secondary)
      }
      if showSteps && disposition == nil { CoachSessionSteps(session: session) }
    }
    .padding(.vertical, 3)
  }
}

struct CoachSessionSteps: View {
  let session: CoachSession

  var body: some View {
    ForEach(Array(session.steps.enumerated()), id: \.offset) { _, step in
      LabeledContent(coachText("step.\(step.kind.rawValue)")) {
        VStack(alignment: .trailing) {
          if let minutes = step.minutes {
            Text(String(format: coachText("format.minutes"), minutes))
          } else if let meters = step.distanceMeters {
            Text(coachDistance(meters))
          }
          Text(coachText("effort.\(step.effort.rawValue)")).foregroundStyle(.secondary)
        }
      }
    }
  }
}

struct CoachEditScreen: View {
  enum Action: String, CaseIterable, Identifiable {
    case move, shorten, easy, skip
    var id: Self { self }
  }

  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var store: CoachPlanStore
  @State private var action: Action = .move
  @State private var date: Date
  @State private var minutes: Int
  @State private var preview: CoachPlanPreview?
  @State private var error: String?
  let session: CoachSession
  let plan: CoachPlan

  init(session: CoachSession, plan: CoachPlan) {
    self.session = session
    self.plan = plan
    _date = State(initialValue: session.date)
    _minutes = State(initialValue: max(5, (session.plannedMinutes ?? 6) - 1))
  }

  var body: some View {
    let calendar = coachCalendar(for: plan)
    Form {
      if let preview {
        CoachEditComparison(preview: preview, calendar: calendar)
        Section {
          Button(coachText("session.apply")) {
            do {
              try store.apply(preview)
              dismiss()
            } catch { self.error = error.localizedDescription }
          }.accessibilityIdentifier("coach.edit.apply")
          Button(coachText("action.back")) { self.preview = nil }
        }
      } else {
        Section {
          Picker(coachText("session.edit"), selection: $action) {
            ForEach(actions) { choice in Text(coachText("edit.\(choice.rawValue)")).tag(choice) }
          }
          if action == .move {
            DatePicker(coachText("plan.date"), selection: $date, displayedComponents: .date)
              .environment(\.calendar, calendar)
              .environment(\.timeZone, calendar.timeZone)
          } else if action == .shorten {
            let minimum = max(5, session.steps.count)
            Stepper(String(format: coachText("format.minutes"), minutes), value: $minutes,
              in: minimum...max(minimum, (session.plannedMinutes ?? 6) - 1))
          }
        }
        Section {
          Button(coachText("plan.preview")) {
            error = nil
            do { preview = try store.preview(edit) } catch { self.error = error.localizedDescription }
          }.accessibilityIdentifier("coach.edit.preview")
        }
      }
      if let error { Section { Text(error).foregroundStyle(.red) } }
    }
    .navigationTitle(coachText("session.edit"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ToolbarItem(placement: .cancellationAction) { Button(coachText("action.cancel")) { dismiss() } } }
  }

  private var actions: [Action] {
    Action.allCases.filter {
      switch $0 {
      case .shorten: (session.plannedMinutes ?? 0) > max(5, session.steps.count)
      case .easy: session.kind != .easy
      case .move, .skip: true
      }
    }
  }

  private var edit: CoachPlanEdit {
    switch action {
    case .move: .move(session.id, date)
    case .shorten: .shorten(session.id, minutes)
    case .easy: .easy(session.id)
    case .skip: .skip(session.id)
    }
  }
}

struct CoachEditComparison: View {
  let preview: CoachPlanPreview
  let calendar: Calendar

  var body: some View {
    Section(coachText("edit.before")) {
      CoachSessionRow(session: preview.before, calendar: calendar, showSteps: true)
    }
    Section(coachText("edit.after")) {
      if let after = preview.after {
        CoachSessionRow(session: after, calendar: calendar, showSteps: true)
      } else if let disposition = preview.disposition {
        Text(coachText("session.\(disposition.rawValue)"))
      }
    }
  }
}

func coachDate(_ date: Date, calendar: Calendar) -> String {
  let formatter = DateFormatter()
  formatter.calendar = calendar
  formatter.timeZone = calendar.timeZone
  formatter.dateStyle = .medium
  return formatter.string(from: date)
}

private func coachDistance(_ meters: Int) -> String {
  let metric = AppRuntime.defaults.string(forKey: "units") != "imperial"
  let scaled = Double(meters) / (metric ? 1_000 : 1_609.344)
  let value = scaled.formatted(.number.precision(.fractionLength(0...2)))
  return String(format: coachText(metric ? "format.kilometers" : "format.miles"), value)
}
