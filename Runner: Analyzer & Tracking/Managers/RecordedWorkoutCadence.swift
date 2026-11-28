import Foundation
import HealthKit
import RunCore

/// Reads completed-run steps while keeping source identity inside HealthKit import.
struct RecordedWorkoutCadence {
  static let stepKey = HKQuantityTypeIdentifier.stepCount.rawValue
  let stepsPerMinute: Double?
  let stepIntervals: [TimedValue]

  init(stepsPerMinute: Double? = nil, stepIntervals: [TimedValue] = []) {
    self.stepsPerMinute = stepsPerMinute
    self.stepIntervals = stepIntervals
  }

  func apply(to run: inout RunData, preserving previous: RunData?) {
    let previousCadence = previous.flatMap { WorkoutSummaryMetrics.averageCadence($0) }
    run.averageCadenceStepsPerMinute = stepsPerMinute ?? previousCadence
    let previousIntervals = previous?.dynamics[Self.stepKey]
    if stepIntervals.isEmpty || (stepsPerMinute == nil && previousCadence != nil) {
      run.dynamics[Self.stepKey] = previousIntervals ?? (stepIntervals.isEmpty ? nil : stepIntervals)
    } else {
      run.dynamics[Self.stepKey] = stepIntervals
    }
  }

  static func read(
    _ workout: HKWorkout, pauses: [Pause], in store: HKHealthStore, diagnostic: Bool = false
  ) async throws -> Self {
    let stepType = HKQuantityType(.stepCount)
    let start = workout.startDate, end = workout.endDate
    guard end > start else { return Self() }
    let elapsed = end.timeIntervalSince(start)
    let recordedDuration = workout.duration
    let activeSeconds = min(
      recordedDuration.isFinite && recordedDuration > 0 ? recordedDuration : elapsed,
      RunCalculator.activeSeconds(from: start, to: end, pauses: pauses))
    let linked = HKQuery.predicateForObjects(from: workout)
    let attachedTotal = workout.statistics(for: stepType)?.sumQuantity()?.doubleValue(for: .count())
    let isWatchWorkout = isAppleWatch(workout)
    let isManualWorkout = isManuallyEntered(workout)
    var queryError: Error?
    #if DEBUG
      var diagnosticErrors: [String] = []
    #endif
    func recordFailure(_ error: Error, stage: String) {
      #if DEBUG
        if diagnostic { diagnosticErrors.append("\(stage):\(diagnosticError(error))") }
      #endif
      // Reviewing Health access schedules a fresh backfill once permissions change.
      if let error = error as? HKError,
        [.errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorRequiredAuthorizationDenied]
          .contains(error.code) { return }
      queryError = queryError ?? error
    }
    var linkedSamples: [HKQuantitySample] = []
    var linkedSamplesAvailable = false
    if !isManualWorkout {
      do {
        linkedSamples = try await samples(in: store, type: stepType, matching: linked)
        linkedSamplesAvailable = true
      } catch {
        recordFailure(error, stage: "linked-samples")
      }
    }
    let eligibleLinked = linkedSamples.filter {
      !isManuallyEntered($0) && (!isWatchWorkout || !isIPhone($0))
    }
    let linkedIntervals = WorkoutSummaryMetrics.normalizedStepSamples(
      intervals(eligibleLinked), from: start, to: end, pauses: pauses)
    let usableAttachedTotal = !isManualWorkout && linkedSamples.count == eligibleLinked.count
      ? attachedTotal : nil
    let attachedCadence = cadence(total: usableAttachedTotal, activeSeconds: activeSeconds)

    var linkedTotal: Double?
    var linkedStatisticsAvailable = false
    if (attachedCadence == nil || diagnostic), !isManualWorkout, linkedSamplesAvailable || diagnostic {
      // Restrict the aggregate to eligible linked samples if HealthKit has any edits.
      let predicate = linkedSamples.count == eligibleLinked.count ? linked : eligibleLinked.isEmpty ? nil
        : HKQuery.predicateForObjects(with: Set(eligibleLinked.map(\.uuid)))
      if let predicate {
        do {
          linkedTotal = try await sum(in: store, type: stepType, matching: predicate)
          linkedStatisticsAvailable = true
        } catch {
          recordFailure(error, stage: "linked-statistics")
        }
      } else {
        linkedStatisticsAvailable = true
      }
    }
    let linkedIntervalCadence = WorkoutSummaryMetrics.cadence(
      from: linkedIntervals, start: start, end: end, pauses: pauses)
    let normalizedTotal = linkedIntervals.reduce(0) { $0 + $1.value }
    // A linked workout total can lack split timing. When there is distributed
    // data, require its total to agree with the non-overlapping active intervals.
    let linkedTotalMatchesIntervals = linkedIntervalCadence != nil
      && linkedTotal.map { abs($0 - normalizedTotal) <= 1 } == true
    let hasUntimedTotal = eligibleLinked.count <= 1 && eligibleLinked.allSatisfy { $0.endDate <= $0.startDate }
    let linkedTotalCadence = linkedSamplesAvailable && (hasUntimedTotal || linkedTotalMatchesIntervals)
      ? cadence(total: linkedTotal, activeSeconds: activeSeconds) : nil

    var amount = attachedCadence ?? linkedTotalCadence ?? linkedIntervalCadence
    var method = attachedCadence != nil ? "workout-total" : linkedTotalCadence != nil ? "linked-total"
      : linkedIntervalCadence != nil ? "linked-intervals" : "unavailable"
    var samplesForSplits = linkedIntervals
    var matchingWatchSampleCount = 0
    var appleWatchSampleCount: Int?
    if amount == nil || linkedIntervalCadence == nil || diagnostic {
      let candidates: [[HKQuantitySample]]
      do {
        let window = try await matchingWatchStepStreams(for: workout, in: store, type: stepType)
        candidates = window.streams
        appleWatchSampleCount = window.appleWatchSampleCount
      } catch {
        recordFailure(error, stage: "watch-window")
        candidates = []
      }
      for candidate in candidates {
        matchingWatchSampleCount = max(matchingWatchSampleCount, candidate.count)
        let watchIntervals = WorkoutSummaryMetrics.normalizedStepSamples(
          intervals(candidate), from: start, to: end, pauses: pauses)
        guard let matchingWatchCadence = WorkoutSummaryMetrics.cadence(
          from: watchIntervals, start: start, end: end, pauses: pauses) else { continue }
        if amount == nil {
          amount = matchingWatchCadence
          method = "watch-window"
        }
        if linkedIntervalCadence == nil { samplesForSplits = watchIntervals }
        break
      }
    }
    #if DEBUG
      if diagnostic {
        let workoutSteps = attachedTotal.map { $0.isFinite && $0 > 0 } ?? false
        let linkedSteps = linkedStatisticsAvailable ? String(linkedTotal.map { $0.isFinite && $0 > 0 } ?? false) : "unknown"
        let spm = amount.map { String(format: "%.1f", $0) } ?? "none"
        let linkedSampleCount = linkedSamplesAvailable ? bucket(eligibleLinked.count) : "unknown"
        let watchSampleCount = appleWatchSampleCount.map(bucket) ?? "unknown"
        let errors = diagnosticErrors.isEmpty ? "none" : diagnosticErrors.joined(separator: ",")
        writeDiagnostic("workoutSteps=\(workoutSteps) linkedSteps=\(linkedSteps) linkedSamples=\(linkedSampleCount) watchWorkout=\(isWatchWorkout) watchWindowSamples=\(watchSampleCount) watchSamples=\(bucket(matchingWatchSampleCount)) method=\(method) spm=\(spm) errors=\(errors)")
      }
    #endif
    if !diagnostic, amount == nil, let queryError { throw queryError }
    return Self(stepsPerMinute: amount, stepIntervals: samplesForSplits)
  }

  private static func cadence(total: Double?, activeSeconds: Double) -> Double? {
    guard let total, total.isFinite, total > 0, activeSeconds.isFinite, activeSeconds > 0 else { return nil }
    let cadence = 60 * total / activeSeconds
    return cadence.isFinite && cadence > 0 && cadence <= 400 ? cadence : nil
  }

  private static func isManuallyEntered(_ sample: HKSample) -> Bool {
    sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool == true
  }

  private static func isAppleWatch(_ sample: HKSample) -> Bool {
    let product = sample.sourceRevision.productType?.lowercased()
    if let model = sample.device?.model?.lowercased() {
      if model.contains("iphone") { return false }
      if model.contains("watch") {
        if let manufacturer = sample.device?.manufacturer?.lowercased() {
          return manufacturer.hasPrefix("apple")
        }
        return model.contains("apple watch") || product?.hasPrefix("watch") == true
      }
    }
    return product?.hasPrefix("watch") == true
  }

  private static func isIPhone(_ sample: HKSample) -> Bool {
    if let model = sample.device?.model?.lowercased() {
      if model.contains("iphone") { return true }
      if model.contains("watch") { return false }
    }
    return sample.sourceRevision.productType?.lowercased().hasPrefix("iphone") == true
  }

  private static func intervals(_ samples: [HKQuantitySample]) -> [TimedValue] {
    samples.map {
      TimedValue(start: $0.startDate, end: $0.endDate, value: $0.quantity.doubleValue(for: .count()))
    }
  }

  private static func deviceIdentifier(_ sample: HKSample) -> String? {
    guard let identifier = sample.device?.localIdentifier, !identifier.isEmpty else { return nil }
    return identifier
  }

  private static func matchingWatchStepStreams(
    for workout: HKWorkout, in store: HKHealthStore, type: HKQuantityType
  ) async throws -> (streams: [[HKQuantitySample]], appleWatchSampleCount: Int) {
    guard isAppleWatch(workout), !isManuallyEntered(workout) else { return ([], 0) }
    let source = workout.sourceRevision.source
    let identifier = deviceIdentifier(workout)
    let window = HKQuery.predicateForSamples(
      withStart: workout.startDate, end: workout.endDate, options: [])
    let candidates = try await samples(in: store, type: type, matching: window).filter {
      // Prorating a condensed all-day sample could falsely look like full coverage.
      let contained = $0.startDate >= workout.startDate && $0.endDate <= workout.endDate
      let shortBoundarySample = $0.endDate.timeIntervalSince($0.startDate) <= 300
      return isAppleWatch($0) && !isManuallyEntered($0) && (contained || shortBoundarySample)
    }
    let matchingSource = candidates.filter { $0.sourceRevision.source == source }
    var streams: [[HKQuantitySample]] = []
    if let identifier {
      // An exact Watch device ID can identify steps saved by a different writer.
      let exactDevice = candidates.filter { deviceIdentifier($0) == identifier }
      let bySource = Dictionary(grouping: exactDevice, by: { $0.sourceRevision.source })
      if let sameSource = bySource[source] { streams.append(sameSource) }
      if bySource.count == 1, bySource[source] == nil, let onlySource = bySource.values.first {
        streams.append(onlySource)
      }
    }
    // Fall back to the exact workout writer only if the Watch identity is coherent.
    // An app's source can write for multiple devices; its bundle alone is insufficient.
    let coherentSource = matchingSource.filter {
      if let identifier, let candidateID = deviceIdentifier($0) { return candidateID == identifier }
      return true
    }
    let devices = Set(coherentSource.compactMap(deviceIdentifier))
    let products = Set(coherentSource.compactMap { $0.sourceRevision.productType?.lowercased() })
    let workoutProduct = workout.sourceRevision.productType?.lowercased()
    if !coherentSource.isEmpty, devices.count <= 1, products.count <= 1,
      products.isEmpty || (workoutProduct.map(products.contains) ?? true) {
      streams.append(coherentSource)
    }
    return (streams, candidates.count)
  }

  private static func samples(
    in store: HKHealthStore, type: HKQuantityType, matching predicate: NSPredicate
  ) async throws -> [HKQuantitySample] {
    let query = HKSampleQueryDescriptor(
      predicates: [.quantitySample(type: type, predicate: predicate)], sortDescriptors: [])
    do {
      return try await query.result(for: store)
    } catch let error as HKError where error.code == .errorNoData {
      return []
    }
  }

  private static func sum(
    in store: HKHealthStore, type: HKQuantityType, matching predicate: NSPredicate
  ) async throws -> Double? {
    let query = HKStatisticsQueryDescriptor(
      predicate: .quantitySample(type: type, predicate: predicate), options: .cumulativeSum)
    do {
      return try await query.result(for: store)?.sumQuantity()?.doubleValue(for: .count())
    } catch let error as HKError where error.code == .errorNoData {
      return nil
    }
  }

  #if DEBUG
    static func writeDiagnostic(_ result: String) {
      try? FileHandle.standardError.write(contentsOf: Data("RUNNER_CADENCE \(result)\n".utf8))
    }

    static func diagnosticError(_ error: Error) -> String {
      let error = error as NSError
      let domain = error.domain == HKErrorDomain ? "HealthKit" : "other"
      return "\(domain):\(error.code)"
    }

    private static func bucket(_ count: Int) -> String {
      count == 0 ? "0" : count <= 10 ? "1-10" : "11+"
    }
  #endif
}
