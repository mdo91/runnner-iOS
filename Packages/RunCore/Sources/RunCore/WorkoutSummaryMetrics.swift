import Foundation

/// Prefer recorded workout aggregates; interval-derived values never invent samples across gaps or pauses.
public enum WorkoutSummaryMetrics {
  public static func averagePower(_ run: RunData, from start: Date? = nil, to end: Date? = nil) -> Double? {
    // A few available samples must not replace a recorded full-workout aggregate.
    if start == nil && end == nil, let recorded = run.averagePowerWatts,
      recorded.isFinite, (0...3000).contains(recorded) { return recorded }
    return average(run.dynamics["HKQuantityTypeIdentifierRunningPower"] ?? [],
      from: start ?? run.start, to: end ?? run.end, pauses: run.pauses, range: 0...3000)
  }

  public static func averageCadence(_ run: RunData, from start: Date? = nil, to end: Date? = nil) -> Double? {
    if start == nil && end == nil, let recorded = run.averageCadenceStepsPerMinute,
      recorded.isFinite, recorded > 0, recorded <= 400 { return recorded }
    return cadence(from: run.dynamics["HKQuantityTypeIdentifierStepCount"] ?? [],
      start: max(start ?? run.start, run.start), end: min(end ?? run.end, run.end), pauses: run.pauses)
  }

  public static func cadence(
    from samples: [TimedValue], start: Date, end: Date, pauses: [Pause],
    minimumCoverage: Double = 0.9
  ) -> Double? {
    guard (0...1).contains(minimumCoverage), end > start else { return nil }
    let active = RunCalculator.activeSeconds(from: start, to: end, pauses: pauses)
    guard active.isFinite, active > 0 else { return nil }
    let intervals = normalizedStepSamples(samples, from: start, to: end, pauses: pauses)
    let covered = intervals.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) }
    guard covered > 0, covered / active >= minimumCoverage else { return nil }
    let steps = intervals.reduce(0.0) { $0 + $1.value }
    let rate = 60 * steps / covered
    return rate.isFinite && rate > 0 && rate <= 400 ? rate : nil
  }

  /// Clips recorded counts proportionally to the requested active windows. Identical
  /// records count once, and conflicting overlapping totals contribute neither steps nor time.
  public static func normalizedStepSamples(
    _ samples: [TimedValue], from start: Date, to end: Date, pauses: [Pause]
  ) -> [TimedValue] {
    guard end > start, end.timeIntervalSince(start).isFinite else { return [] }
    let candidates = samples.filter {
      $0.value.isFinite && $0.value >= 0 && $0.end > $0.start
        && $0.end.timeIntervalSince($0.start).isFinite && $0.start < end && $0.end > start
    }.sorted {
      if $0.start != $1.start { return $0.start < $1.start }
      if $0.end != $1.end { return $0.end < $1.end }
      return $0.value < $1.value
    }

    // An overlap with unequal totals does not reveal which sample contributed the
    // steps. Drop the conflicting group instead of favoring either count.
    var unambiguous: [TimedValue] = []
    var previous: TimedValue?
    var first: TimedValue?
    var groupEnd = start
    var hasConflict = false
    for sample in candidates {
      guard previous != sample else { continue }
      previous = sample
      if sample.start >= groupEnd || first == nil {
        if let first, !hasConflict { unambiguous.append(first) }
        first = sample
        groupEnd = sample.end
        hasConflict = false
      } else {
        groupEnd = max(groupEnd, sample.end)
        hasConflict = true
      }
    }
    if let first, !hasConflict { unambiguous.append(first) }

    let paused = RunCalculator.pauses(pauses, from: start, to: end)
    var intervals: [TimedValue] = []
    for sample in unambiguous {
      var cursor = max(start, sample.start)
      let limit = min(end, sample.end)
      let duration = sample.end.timeIntervalSince(sample.start)
      func appendActiveSegment(until end: Date) {
        guard end > cursor else { return }
        let share = end.timeIntervalSince(cursor) / duration
        intervals.append(TimedValue(start: cursor, end: end, value: sample.value * share))
      }
      for pause in paused where pause.end > cursor && pause.start < limit {
        appendActiveSegment(until: pause.start)
        cursor = max(cursor, pause.end)
      }
      appendActiveSegment(until: limit)
    }
    return intervals
  }

  public static func average(_ samples: [TimedValue], from start: Date, to end: Date,
    pauses: [Pause], range: ClosedRange<Double>) -> Double? {
    let valid = samples.filter { $0.start < end && ($0.end > start || $0.start >= start.addingTimeInterval(-30)) }
      .sorted { $0.start < $1.start }
    var weighted = 0.0, covered = 0.0
    for (index, sample) in valid.enumerated() {
      guard sample.value.isFinite, range.contains(sample.value) else { continue }
      let next = index + 1 < valid.count ? valid[index + 1].start : end
      let recordedEnd = sample.end > sample.start ? sample.end : sample.start.addingTimeInterval(30)
      let until = min(end, next, recordedEnd)
      guard until > max(start, sample.start) else { continue }
      let seconds = RunCalculator.activeSeconds(from: max(start, sample.start), to: until, pauses: pauses)
      weighted += sample.value * seconds
      covered += seconds
    }
    return covered > 0 ? weighted / covered : nil
  }
}
