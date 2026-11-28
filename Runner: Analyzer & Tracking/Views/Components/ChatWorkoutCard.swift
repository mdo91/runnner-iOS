import Charts
import RunCore
import SwiftUI

/// The card and AI use the same immutable, measured workout attachment.
struct ChatWorkoutCard: View {
  let run: ChatRunContext
  var shared = false
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var expanded = false
  @State private var selectedX: Double?
  private var points: [ChatPacePoint] { run.paceSeries ?? [] }
  private var distanceAxis: Bool { !points.isEmpty && points.allSatisfy { $0.distanceMeters != nil } }
  private func x(_ point: ChatPacePoint) -> Double {
    distanceAxis ? (point.distanceMeters ?? 0) / run.units.metersPerUnit : point.elapsedSeconds / 60
  }
  private func y(_ point: ChatPacePoint) -> Double { point.secondsPerKm * run.units.metersPerUnit / 1000 / 60 }
  private var selectedPoint: ChatPacePoint? {
    guard let selectedX else { return nil }
    return points.min { abs(x($0) - selectedX) < abs(x($1) - selectedX) }
  }
  private var baseline: Double { (points.map(y).max() ?? 1) + 0.5 }

  var body: some View {
    Surface {
      VStack(alignment: .leading, spacing: 16) {
        HStack(alignment: .top, spacing: 10) {
          Image(systemName: run.isSample ? "sparkles" : "figure.run")
            .foregroundStyle(RunnerStyle.accent).accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 4) {
            Text(shared ? "Chat.context.shared".localized : run.sourceLabel).font(.subheadline.weight(.semibold))
            Text(run.isSample ? "Chat.sampleDetail".localized : run.date.formatted(date: .abbreviated, time: .shortened))
              .font(.caption).foregroundStyle(RunnerStyle.muted).fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 0)
        }
        let layout = typeSize.isAccessibilitySize
          ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
          : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
          metric("Chat.metric.distance", value: run.distanceText, id: "distance")
          metric("Chat.metric.duration", value: run.durationText, id: "duration")
          metric("Chat.metric.pace", value: run.paceText, id: "pace")
        }
        paceChart
        zoneDetails
        Button { expanded.toggle() } label: {
          HStack(alignment: .center, spacing: 10) {
            Text((expanded ? "Chat.workout.hideDetails" : "Chat.workout.showDetails").localized)
              .font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
          }.foregroundStyle(RunnerStyle.accent).frame(minHeight: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityIdentifier("chat.context.expand")
        if expanded { details }

      }
    }.accessibilityElement(children: .contain).accessibilityIdentifier("chat.context")
  }

  @ViewBuilder private var paceChart: some View {
    if points.count >= 2 {
      VStack(alignment: .leading, spacing: 8) {
        Text("Chat.workout.paceChart".localized).font(.caption.weight(.semibold))
        Chart {
          ForEach(Array(points.enumerated()), id: \.offset) { _, point in
            AreaMark(x: .value("x", x(point)), yStart: .value("pace", y(point)),
              yEnd: .value("baseline", baseline), series: .value("segment", point.segment))
              .foregroundStyle(RunnerStyle.accent.opacity(0.14))
            LineMark(x: .value("x", x(point)), y: .value("pace", y(point)), series: .value("segment", point.segment))
              .foregroundStyle(RunnerStyle.accent).lineStyle(StrokeStyle(lineWidth: 2))
            PointMark(x: .value("x", x(point)), y: .value("pace", y(point)))
              .foregroundStyle(RunnerStyle.accent).symbolSize(8)
          }
          if let point = selectedPoint {
            RuleMark(x: .value("selected", x(point))).foregroundStyle(RunnerStyle.muted)
            PointMark(x: .value("selected", x(point)), y: .value("pace", y(point))).foregroundStyle(RunnerStyle.accent)
          }
        }
        .chartYScale(domain: .automatic(includesZero: false, reversed: true))
        .chartYAxis {
          AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
            AxisGridLine().foregroundStyle(RunnerStyle.border)
            AxisValueLabel {
              if let minutes = value.as(Double.self) { Text(UnitSystem.duration(minutes * 60)).font(.system(size: 11)) }
            }
          }
        }
        .chartXAxis {
          AxisMarks(values: .automatic(desiredCount: 4)) { value in
            AxisGridLine().foregroundStyle(RunnerStyle.border)
            AxisValueLabel {
              if let tick = value.as(Double.self) {
                Text(tick.formatted(.number.precision(.fractionLength(0...1)))).font(.system(size: 11))
              }
            }
          }
        }
        .chartXAxisLabel {
          Text(distanceAxis ? run.units.distanceUnit : "Common.Copy.elapsedMinutes.text".localized).font(.system(size: 11))
        }
        .chartYAxisLabel { Text("min/" + run.units.distanceUnit).font(.system(size: 11)) }
        .chartXSelection(value: $selectedX)
        .frame(height: typeSize.isAccessibilitySize ? 160 : 125)
        .accessibilityLabel("Chat.workout.paceChart".localized).accessibilityIdentifier("chat.context.chart")
        if let point = selectedPoint {
          Text("\(UnitSystem.duration(point.elapsedSeconds)) · \(run.units.pace(point.secondsPerKm)) /\(run.units.distanceUnit)")
            .font(.caption.monospacedDigit()).foregroundStyle(RunnerStyle.muted)
            .accessibilityIdentifier("chat.context.chart.selection")
        }
      }
    } else {
      Text("Chat.workout.noPaceChart".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("chat.context.chart.unavailable")
    }
  }

  private var details: some View {
    VStack(alignment: .leading, spacing: 18) {
      let metrics = detailMetrics
      let columnCount = typeSize.isAccessibilitySize ? 1 : 2
      Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 16) {
        ForEach(Array(stride(from: 0, to: metrics.count, by: columnCount)), id: \.self) { start in
          GridRow(alignment: .top) {
            ForEach(start..<min(start + columnCount, metrics.count), id: \.self) { index in
              let item = metrics[index]
              metric(item.key, value: item.value, id: item.id)
            }
          }
        }
      }
      if let source = run.sourceName { Text(source).font(.caption).foregroundStyle(RunnerStyle.muted) }
      Text("Chat.workout.missingData".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
        .fixedSize(horizontal: false, vertical: true)
      splitDetails
      recoveryChart
    }.accessibilityElement(children: .contain).accessibilityIdentifier("chat.context.details")
  }

  private struct CardMetric {
    let key: String
    let value: String
    let id: String
    init(_ key: String, _ value: String, _ id: String) { self.key = key; self.value = value; self.id = id }
  }
  private var detailMetrics: [CardMetric] {
    var values: [CardMetric] = [
      CardMetric("Common.Copy.activeEnergy.text",
        WorkoutCaloriesDisplay.value(run.activeEnergyKcal).map { "\($0) kcal" } ?? unavailable, "activeEnergy"),
      CardMetric("Common.Copy.totalEnergy.text",
        WorkoutCaloriesDisplay.value(run.totalEnergyKcal).map { "\($0) kcal" } ?? unavailable, "totalEnergy"),
      CardMetric("Common.Copy.averageCadence.text", CadenceDisplay.value(run.averageCadenceStepsPerMinute) ?? CadenceDisplay.unavailable, "cadence"),
      CardMetric("Chat.workout.elapsed", run.elapsedSeconds.map(UnitSystem.duration) ?? unavailable, "elapsed"),
      CardMetric("Common.Copy.averageHeartRate.text", run.heartRateText, "heartRate"),
      CardMetric("Chat.workout.maxHeartRate", number(run.maxHeartRate, unit: "bpm"), "maxHeartRate"),
      CardMetric("Chat.workout.elevation", run.elevationGainMeters.map { "\(run.units.elevation($0)) \(run.units.elevationUnit)" } ?? unavailable, "elevation"),
      CardMetric("Chat.workout.power", number(run.averagePowerWatts, unit: "W"), "power"),
      CardMetric("Chat.workout.effort", number(run.perceivedEffort, unit: "/10"), "effort")
    ]
    if let temperature = run.weatherTemperatureCelsius {
      values.append(CardMetric("Chat.workout.temperature", number(run.units == .metric ? temperature : temperature * 9 / 5 + 32,
        unit: run.units == .metric ? "°C" : "°F"), "temperature"))
    }
    if let humidity = run.weatherHumidityPercent {
      values.append(CardMetric("Chat.workout.humidity", number(humidity, unit: "%"), "humidity"))
    }
    if let indoor = run.indoor {
      values.append(CardMetric("Chat.workout.type", (indoor ? "Common.Copy.iNDOORRUN.text" : "Common.Copy.oUTDOORRUN.text").localized, "type"))
    }
    return values
  }

  @ViewBuilder private var splitDetails: some View {
    if let splits = run.splits, !splits.isEmpty {
      VStack(alignment: .leading, spacing: 12) {
        Divider()
        Text("Common.Copy.splits.text".localized).font(.subheadline.weight(.semibold))
        Text((run.units == .metric ? "Common.Copy.perKilometer.text" : "Common.Copy.perMile.text").localized)
          .font(.caption).foregroundStyle(RunnerStyle.muted)
        ForEach(splits) { split in
          VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
              Text("\(split.index)").font(.caption.weight(.bold)).foregroundStyle(RunnerStyle.accent)
              Text("\(UnitSystem.duration(split.movingSeconds)) · \(run.units.pace(split.averagePaceSecondsPerKm)) /\(run.units.distanceUnit)")
                .font(.subheadline.weight(.medium)).monospacedDigit()
            }
            Text(splitDescription(split)).font(.caption).foregroundStyle(RunnerStyle.muted)
              .fixedSize(horizontal: false, vertical: true)
          }.accessibilityElement(children: .combine).accessibilityIdentifier("chat.context.split.\(split.index)")
        }
        if run.hasMoreSplits { Text("Chat.workout.sampledSplits".localized).font(.caption).foregroundStyle(RunnerStyle.muted) }
      }.accessibilityElement(children: .contain).accessibilityIdentifier("chat.context.splits")
    }
  }
  private func splitDescription(_ split: ChatRunSplit) -> String {
    [number(split.distanceMeters / run.units.metersPerUnit, unit: run.units.distanceUnit, decimals: 2),
      split.averageHeartRate.map { number($0, unit: "bpm") },
      split.averagePowerWatts.map { number($0, unit: "W") },
      CadenceDisplay.value(split.averageCadenceStepsPerMinute)].compactMap { $0 }.joined(separator: " · ")
  }

  private var reportedZones: [ChatHeartRateZone] {
    (run.heartRateZones ?? []).filter {
      (1...9).contains($0.zone) && $0.seconds.isFinite && $0.seconds >= 0
        && ($0.lowerBoundBpm.map { $0.isFinite } ?? true)
        && ($0.upperBoundBpm.map { $0.isFinite } ?? true)
    }.sorted { $0.zone < $1.zone }
  }

  private var zoneDuration: Double {
    let observed = reportedZones.reduce(0) { $0 + $1.seconds }
      + (run.belowZoneOneSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0)
    let moving = run.movingSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
    return max(1, observed, moving)
  }

  private var zoneDetails: some View {
    VStack(alignment: .leading, spacing: 12) {
      Divider()
      Text("Chat.workout.zones".localized).font(.subheadline.weight(.semibold))
      if reportedZones.isEmpty {
        Text("Chat.workout.noZones".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("chat.context.zones.unavailable")
      } else {
        Text(zoneSourceText).font(.caption).foregroundStyle(RunnerStyle.muted)
          .accessibilityIdentifier("chat.context.zones.source")
          .fixedSize(horizontal: false, vertical: true)
        ForEach(reportedZones) { zone in
          VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
              HStack { zoneLabel(zone); Spacer(minLength: 8); zoneRange(zone) }
              VStack(alignment: .leading, spacing: 4) { zoneLabel(zone); zoneRange(zone) }
            }.font(.caption)
            ProgressView(value: zone.seconds, total: zoneDuration)
              .tint(RunnerStyle.accent).accessibilityHidden(true)
          }
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("chat.context.zone.\(zone.zone)")
        }
        if let below = run.belowZoneOneSeconds, below.isFinite, below > 0 {
          Text("Chat.workout.belowZones".localized(UnitSystem.duration(below)))
            .font(.caption).foregroundStyle(RunnerStyle.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("chat.context.zones.below")
        }
      }
      if let coverage = run.heartRateCoverage, coverage.isFinite {
        Text("Chat.workout.coverage".localized(String(Int((min(1, max(0, coverage)) * 100).rounded()))))
          .font(.caption).foregroundStyle(RunnerStyle.muted)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("chat.context.zones.coverage")
      }
    }.accessibilityElement(children: .contain).accessibilityIdentifier("chat.context.zones")
  }
  private func zoneLabel(_ zone: ChatHeartRateZone) -> some View {
    Text("Chat.workout.zone".localized(String(zone.zone)) + " · " + UnitSystem.duration(zone.seconds)).monospacedDigit()
  }
  private var zoneSourceText: String {
    switch run.heartRateZoneSource {
    case "appleSystem": return "Chat.workout.zoneSource.appleSystem".localized
    case "appleUser": return "Chat.workout.zoneSource.appleUser".localized
    case "appleApp": return "Chat.workout.zoneSource.appleApp".localized
    default: return "Chat.workout.zoneSource".localized
    }
  }
  private func zoneRange(_ zone: ChatHeartRateZone) -> some View {
    let lower = zone.lowerBoundBpm.map { $0.formatted(.number.precision(.fractionLength(0...1))) }
    let upper = zone.upperBoundBpm.map { $0.formatted(.number.precision(.fractionLength(0...1))) }
    let range: String
    switch (lower, upper) {
    case let (.some(lower), .some(upper)): range = lower + "–" + upper + " bpm"
    case let (.none, .some(upper)): range = "Chat.workout.zoneUpperBound".localized(upper)
    case let (.some(lower), .none): range = "Chat.workout.zoneLowerBound".localized(lower)
    case (.none, .none): range = "Chat.value.unavailable".localized
    }
    return Text(range).foregroundStyle(RunnerStyle.muted)
  }

  @ViewBuilder private var recoveryChart: some View {
    if let values = run.postWorkoutHeartRate, !values.isEmpty {
      VStack(alignment: .leading, spacing: 10) {
        Divider()
        Text("Chat.workout.recovery".localized).font(.subheadline.weight(.semibold))
        Chart {
          ForEach(Array(values.enumerated()), id: \.offset) { _, point in
            PointMark(x: .value("seconds", point.secondsAfterEnd), y: .value("bpm", point.bpm)).foregroundStyle(RunnerStyle.accent)
          }
        }.chartXAxisLabel("Chat.workout.secondsAfter".localized).chartYAxisLabel("bpm")
          .chartYScale(domain: .automatic(includesZero: false)).frame(height: 125)
        Text("Chat.workout.recoverySource".localized).font(.caption).foregroundStyle(RunnerStyle.muted)
      }.accessibilityIdentifier("chat.context.recovery")
    }
  }

  private var unavailable: String { "Chat.value.unavailable".localized }
  private func number(_ value: Double?, unit: String, decimals: Int = 0) -> String {
    guard let value, value.isFinite else { return unavailable }
    return value.formatted(.number.precision(.fractionLength(decimals))) + " " + unit
  }
  private func metric(_ key: String, value: String, id: String) -> some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(key.localized).font(.caption).foregroundStyle(RunnerStyle.muted)
      Text(value).font(.subheadline.weight(.semibold)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
      .accessibilityElement(children: .combine).accessibilityIdentifier("chat.context.metric.\(id)")
  }
}
