import RunCore
import SwiftData
import SwiftUI

struct CoachScreen: View {
  @EnvironmentObject private var store: CoachPlanStore
  @EnvironmentObject private var analytics: AnalyticsStore
  @EnvironmentObject private var coachAI: CoachAIModel
  @Query(filter: #Predicate<DeletedHealthRecord> { $0.kind == "run" })
  private var deletedRuns: [DeletedHealthRecord]
  @AppStorage("units") private var unitPreference = "metric"
  @State private var createPlan = false
  @State private var selectedWeek: Int?
  @State private var editSession: CoachSession?
  @State private var resetPlan = false
  @State private var showAI = false
  @State private var error: String?

  var body: some View {
    List {
      if let state = store.state {
        activePlan(state)
      } else if let issue = store.loadError {
        Section {
          Text(issue)
          Button(coachText("plan.delete"), role: .destructive) { resetPlan = true }
        }
      } else {
        Section {
          Text(coachText("plan.intro"))
          Button(coachText("plan.create")) { createPlan = true }
            .accessibilityIdentifier("coach.create")
        }
      }
    }
    .navigationTitle(coachText("title"))
    .task(id: reviewRefresh) {
      guard !analytics.loading else { return }
      perform {
        let snapshot = analytics.unreadableCount == 0 ? analytics.snapshot : .empty
        try store.reconcileRuns(snapshot: snapshot, deletedRunIDs: Set(deletedRuns.map(\.id)))
      }
    }
    .toolbar {
      if coachAI.configured {
        ToolbarItem(placement: .topBarTrailing) {
          Button(coachAIText("entry")) { showAI = true }
            .accessibilityIdentifier("coach.ai.entry")
        }
      }
    }
    .sheet(isPresented: $showAI, onDismiss: { coachAI.discardDraft() }) {
      NavigationStack { CoachAIDraftingScreen() }
    }
    .sheet(isPresented: $createPlan) {
      NavigationStack { CoachPlanSetup(suggested: baseline) }
    }
    .sheet(item: $editSession) { session in
      NavigationStack {
        if let plan = store.state?.plan {
          CoachEditScreen(session: session, plan: plan)
        }
      }
    }
    .confirmationDialog(coachText("plan.deleteConfirm"), isPresented: $resetPlan, titleVisibility: .visible) {
      Button(coachText("plan.delete"), role: .destructive) {
        perform { try store.clear() }
        selectedWeek = nil
      }
    }
    .alert(coachText("title"), isPresented: Binding(
      get: { error != nil }, set: { if !$0 { error = nil } }
    )) {
      Button(coachText("action.ok"), role: .cancel) { error = nil }
    } message: { Text(error ?? "") }
  }

  private var baseline: CoachBaseline? {
    CoachPlanEngine.suggestBaseline(from: analytics.snapshot.runs, now: AppRuntime.now, calendar: AppRuntime.calendar)
  }

  private var reviewRefresh: CoachReviewRefresh {
    CoachReviewRefresh(
      analyticsRevision: analytics.loading ? nil : analytics.revision,
      planID: store.state?.plan.id, planRevision: store.state?.plan.revision,
      deletedRunIDs: Set(deletedRuns.map(\.id)))
  }

  private var units: UnitSystem { UnitSystem(rawValue: unitPreference) ?? .metric }

  @ViewBuilder private func activePlan(_ state: CoachPlanState) -> some View {
    let plan = state.plan
    let calendar = coachCalendar(for: plan)
    let today = calendar.startOfDay(for: AppRuntime.now)
    let reviews = state.reviews ?? CoachRunLinks()
    let links = reviews.sessions
    let upcoming = plan.sessions.first { $0.date >= today && !state.skipped.contains($0.id) }
    let weeks = Set(plan.sessions.map(\.week)).sorted()
    let recap = CoachWeekRecap(
      plan: plan, links: reviews, skipped: state.skipped, snapshot: analytics.snapshot, now: AppRuntime.now)
    let currentWeek = recap?.week ?? 1
    let week = selectedWeek ?? weeks.first(where: { $0 >= currentWeek }) ?? weeks.last ?? 1

    Section {
      LabeledContent(coachText("plan.goal"), value: coachText("distance.\(plan.request.distance.rawValue)"))
      LabeledContent(coachText("plan.end"), value: coachDate(plan.goalDate, calendar: calendar))
    }
    Section(coachText("plan.today")) {
      if let upcoming {
        CoachSessionRow(session: upcoming, calendar: calendar, showSteps: true)
        if upcoming.date <= today || links[upcoming.id] != nil {
          CoachRunReviewCard(session: upcoming, snapshot: analytics.snapshot, units: units)
        }
        if upcoming.kind != .race && links[upcoming.id] == nil {
          Button(coachText("session.edit")) { editSession = upcoming }
            .accessibilityIdentifier("coach.edit.\(upcoming.kind.rawValue)")
        }
      } else {
        Text(coachText("plan.noUpcoming"))
      }
    }
    Section(coachText("plan.thisWeek")) {
      Picker(coachText("plan.week"), selection: Binding(get: { week }, set: { selectedWeek = $0 })) {
        ForEach(weeks, id: \.self) { value in
          Text(String(format: coachText("format.week"), value)).tag(value)
        }
      }
      ForEach(plan.sessions.filter { $0.week == week }) { session in
        let skipped = state.skipped.contains(session.id)
        let linked = links[session.id] != nil
        DisclosureGroup {
          CoachSessionSteps(session: session)
          if !skipped && (session.date <= today || linked) {
            CoachRunReviewCard(session: session, snapshot: analytics.snapshot, units: units)
          }
          if !skipped && !linked && session.kind != .race && session.date >= today {
            Button(coachText("session.edit")) { editSession = session }
          }
        } label: {
          VStack(alignment: .leading, spacing: 4) {
            CoachSessionRow(session: session, calendar: calendar, skipped: skipped)
            if linked {
              Label(coachText("review.linked"), systemImage: "checkmark.circle")
                .font(.caption).foregroundStyle(.secondary)
            }
          }
        }
      }
    }
    if let suggestion = CoachAdjustmentEngine.propose(
      plan: plan, links: reviews, skipped: state.skipped, edited: state.edited,
      snapshot: analytics.snapshot, now: AppRuntime.now, handledEvidence: state.handledEvidence)
    {
      CoachAdjustmentSection(adjustment: suggestion, calendar: calendar)
    }
    if let recap {
      CoachWeekRecapSection(recap: recap)
    }
    Section {
      if store.canUndo {
        Button(coachText("session.undo")) { perform { try store.undo() } }
      }
      Button(coachText("plan.delete"), role: .destructive) { resetPlan = true }
    }
  }

  private func perform(_ action: () throws -> Void) {
    do { try action() } catch { self.error = error.localizedDescription }
  }
}

private struct CoachReviewRefresh: Equatable {
  let analyticsRevision: Int?
  let planID: UUID?
  let planRevision: Int?
  let deletedRunIDs: Set<UUID>
}

struct CoachPlanSetup: View {
  @Environment(\.dismiss) private var dismiss
  @EnvironmentObject private var store: CoachPlanStore
  @State private var values: CoachSetupValues
  @State private var runsPerWeek: String
  @State private var weeklyMinutes: String
  @State private var longestMinutes: String
  @State private var confirmedBaseline = false
  @State private var draft: CoachPlan?
  @State private var error: String?
  private let suggested: CoachBaseline?
  private let days = [2, 3, 4, 5, 6, 7, 1]
  private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = AppRuntime.calendar.locale ?? .current
    calendar.timeZone = AppRuntime.calendar.timeZone
    return calendar
  }

  init(suggested: CoachBaseline?, initial: CoachSetupValues = CoachSetupValues()) {
    self.suggested = suggested
    _values = State(initialValue: initial)
    _runsPerWeek = State(initialValue: suggested.map { String($0.runsPerWeek) } ?? "")
    _weeklyMinutes = State(initialValue: suggested.map { String($0.weeklyMinutes) } ?? "")
    _longestMinutes = State(initialValue: suggested.map { String($0.longestRunMinutes) } ?? "")
  }

  var body: some View {
    if let draft {
      CoachDraftScreen(plan: draft, onBack: { self.draft = nil }) {
        do {
          try store.start(draft)
          dismiss()
        } catch {
          self.error = error.localizedDescription
          self.draft = nil
        }
      }
    } else {
      setupForm
    }
  }

  private var setupForm: some View {
    Form {
      Section(coachText("plan.goal")) {
        Picker(coachText("plan.distance"), selection: $values.distance) {
          ForEach(CoachRaceDistance.allCases.filter { $0.preset != nil }, id: \.self) { goal in
            Text(coachText("distance.\(goal.rawValue)")).tag(goal)
          }
        }.accessibilityIdentifier("coach.distance")
        Toggle(coachText("plan.haveDate"), isOn: hasDate)
        if values.raceDate != nil {
          DatePicker(coachText("plan.raceDate"), selection: date,
            in: calendar.startOfDay(for: AppRuntime.now)..., displayedComponents: .date)
        }
      }
      Section(coachText("plan.availability")) {
        ForEach(days, id: \.self) { weekday in
          Toggle(dayName(weekday), isOn: isAvailable(weekday))
          if values.minutesByWeekday[weekday] != nil {
            Stepper(String(format: coachText("format.minutes"), values.minutesByWeekday[weekday] ?? 30),
              value: availableMinutes(weekday), in: 10...240, step: 5)
          }
        }
        if !values.minutesByWeekday.isEmpty {
          Picker(coachText("plan.longDay"), selection: $values.longDay) {
            ForEach(days.filter { values.minutesByWeekday[$0] != nil }, id: \.self) { day in
              Text(dayName(day)).tag(day)
            }
          }
        }
      }
      Section(coachText("plan.baseline")) {
        Text(coachText(suggested == nil ? "baseline.manual" : "baseline.suggested"))
          .font(.footnote)
        integerField("baseline.runs", value: $runsPerWeek, id: "coach.baseline.runs")
        integerField("baseline.minutes", value: $weeklyMinutes, id: "coach.baseline.minutes")
        integerField("baseline.longest", value: $longestMinutes, id: "coach.baseline.longest")
        Toggle(coachText("baseline.confirm"), isOn: $confirmedBaseline)
          .accessibilityIdentifier("coach.baseline.confirm")
      }
      if let error { Section { Text(error).foregroundStyle(.red) } }
      Section {
        Button(coachText("plan.preview")) { generate() }
          .disabled(!confirmedBaseline)
          .accessibilityIdentifier("coach.preview")
      }
    }
    .scrollDismissesKeyboard(.interactively)
    .navigationTitle(coachText("plan.create"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar { ToolbarItem(placement: .cancellationAction) { Button(coachText("action.cancel")) { dismiss() } } }
  }

  private var hasDate: Binding<Bool> {
    Binding(get: { values.raceDate != nil }, set: { enabled in
      let days = (values.distance.preset?.weeks ?? 8) * 7
      values.raceDate = enabled ? calendar.date(byAdding: .day, value: days, to: AppRuntime.now) : nil
    })
  }

  private var date: Binding<Date> {
    Binding(get: { values.raceDate ?? AppRuntime.now }, set: { values.raceDate = $0 })
  }

  private func dayName(_ weekday: Int) -> String {
    calendar.weekdaySymbols[weekday - 1]
  }

  private func isAvailable(_ day: Int) -> Binding<Bool> {
    Binding(get: { values.minutesByWeekday[day] != nil }, set: { enabled in
      values.minutesByWeekday[day] = enabled ? 40 : nil
      if values.minutesByWeekday[values.longDay] == nil {
        values.longDay = days.first(where: { values.minutesByWeekday[$0] != nil }) ?? 1
      }
    })
  }

  private func availableMinutes(_ day: Int) -> Binding<Int> {
    Binding(get: { values.minutesByWeekday[day] ?? 40 }, set: { values.minutesByWeekday[day] = $0 })
  }

  private func integerField(_ title: String, value: Binding<String>, id: String) -> some View {
    TextField(coachText(title), text: value)
      .keyboardType(.numberPad).accessibilityIdentifier(id)
  }

  private func generate() {
    error = nil
    guard let runs = Int(runsPerWeek.trimmingCharacters(in: .whitespacesAndNewlines)),
      let weekly = Int(weeklyMinutes.trimmingCharacters(in: .whitespacesAndNewlines)),
      let longest = Int(longestMinutes.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
      error = coachText("error.baseline")
      return
    }
    do {
      draft = try CoachPlanEngine.generate(.init(
        planID: UUID(), distance: values.distance, startDate: AppRuntime.now, raceDate: values.raceDate,
        timeZoneIdentifier: calendar.timeZone.identifier,
        availability: values.minutesByWeekday.map { CoachAvailability(weekday: $0.key, maximumMinutes: $0.value) },
        longRunWeekday: values.longDay,
        baseline: CoachBaseline(runsPerWeek: runs, weeklyMinutes: weekly, longestRunMinutes: longest)
      ))
    } catch let issue as CoachPlanError {
      switch issue {
      case .insufficientBaseline(let required):
        error = String(format: coachText("error.baselineMinimum"), required.runsPerWeek,
          required.weeklyMinutes, required.longestRunMinutes)
      case .raceDateTooSoon(let earliest):
        error = String(format: coachText("error.raceTooSoon"), coachDate(earliest, calendar: calendar))
      case .invalidAvailability: error = coachText("error.availability")
      case .invalidBaseline: error = coachText("error.baseline")
      default: error = coachText("error.plan")
      }
    } catch {
      self.error = coachText("error.plan")
    }
  }
}

private struct CoachDraftScreen: View {
  let plan: CoachPlan
  let onBack: () -> Void
  let onAccept: () -> Void

  var body: some View {
    let calendar = coachCalendar(for: plan)
    List {
      Section {
        LabeledContent(coachText("plan.distance"), value: coachText("distance.\(plan.request.distance.rawValue)"))
        LabeledContent(coachText("plan.start"), value: coachDate(plan.startDate, calendar: calendar))
        LabeledContent(coachText("plan.end"), value: coachDate(plan.goalDate, calendar: calendar))
      }
      ForEach(Set(plan.sessions.map(\.week)).sorted(), id: \.self) { week in
        Section(String(format: coachText("format.week"), week)) {
          ForEach(plan.sessions.filter { $0.week == week }) { session in
            CoachSessionRow(session: session, calendar: calendar)
          }
        }
      }
    }
    .navigationTitle(coachText("plan.preview"))
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .cancellationAction) { Button(coachText("action.back"), action: onBack) }
      ToolbarItem(placement: .confirmationAction) {
        Button(coachText("plan.activate"), action: onAccept).accessibilityIdentifier("coach.activate")
      }
    }
  }
}
