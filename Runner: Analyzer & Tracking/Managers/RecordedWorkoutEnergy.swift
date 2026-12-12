import HealthKit

struct RecordedWorkoutEnergy {
  let activeKilocalories: Double?
  let totalKilocalories: Double?

  static func read(
    _ workout: HKWorkout, in store: HKHealthStore, diagnostic: Bool = false
  ) async -> Self {
    let activeType = HKQuantityType(.activeEnergyBurned)
    let basalType = HKQuantityType(.basalEnergyBurned)
    let activity = wholeRunActivity(in: workout)

    // Older workouts can store active energy only on the legacy workout property.
    var active = Reading(workout.statistics(for: activeType)?.sumQuantity(), source: "workout")
      ?? Reading(workout.totalEnergyBurned, source: "legacy-workout")
      ?? Reading(activity?.statistics(for: activeType)?.sumQuantity(), source: "workout-activity")
    if active == nil {
      active = await linkedSum(for: activeType, workout: workout, in: store, diagnostic: diagnostic)
    }
    guard let active else {
      #if DEBUG
        if diagnostic { print("RUNNER_ENERGY_SOURCES active=none basal=not-read") }
      #endif
      return Self(activeKilocalories: nil, totalKilocalories: nil)
    }

    var basal = Reading(workout.statistics(for: basalType)?.sumQuantity(), source: "workout")
      ?? Reading(activity?.statistics(for: basalType)?.sumQuantity(), source: "workout-activity")
    if basal == nil {
      basal = await linkedSum(for: basalType, workout: workout, in: store, diagnostic: diagnostic)
    }
    #if DEBUG
      if diagnostic { print("RUNNER_ENERGY_SOURCES active=\(active.source) basal=\(basal?.source ?? "none")") }
    #endif
    let total = basal.map { active.kilocalories + $0.kilocalories }.flatMap { $0.isFinite ? $0 : nil }
    return Self(activeKilocalories: active.kilocalories, totalKilocalories: total)
  }

  private static func wholeRunActivity(in workout: HKWorkout) -> HKWorkoutActivity? {
    guard workout.workoutActivities.count == 1, let activity = workout.workoutActivities.first,
      activity.workoutConfiguration.activityType == .running,
      activity.startDate == workout.startDate, activity.endDate == workout.endDate
    else { return nil }
    return activity
  }

  private static func linkedSum(
    for type: HKQuantityType, workout: HKWorkout, in store: HKHealthStore, diagnostic: Bool
  ) async -> Reading? {
    // HealthKit aggregates underlying series for older, condensed workout samples.
    let query = HKStatisticsQueryDescriptor(
      predicate: .quantitySample(type: type, predicate: HKQuery.predicateForObjects(from: workout)),
      options: .cumulativeSum)
    do {
      let statistics = try await query.result(for: store)
      return Reading(statistics?.sumQuantity(), source: "workout-samples")
    } catch {
      #if DEBUG
        if diagnostic {
          let code = (error as? HKError).map { String($0.code.rawValue) } ?? "unknown"
          print("RUNNER_ENERGY_QUERY type=\(type.identifier) error=\(code)")
        }
      #endif
      return nil
    }
  }

  private struct Reading {
    let kilocalories: Double
    let source: String

    init?(_ quantity: HKQuantity?, source: String) {
      guard let value = quantity?.doubleValue(for: .kilocalorie()), value.isFinite, value >= 0 else { return nil }
      self.kilocalories = value
      self.source = source
    }
  }
}
