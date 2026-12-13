#if DEBUG
  import Foundation
  import RunCore
  import SwiftData

  enum PreviewFixtures {
    static var enabled: Bool { AppRuntime.isFixture }
    @MainActor static func install(in context: ModelContext) throws {
      let scenario = AppRuntime.scenario
      if scenario == "coach-empty" { return }
      if scenario == "health-connected-empty" || scenario == "health-connected-cached" {
        AppRuntime.defaults.set(true, forKey: "healthRequested")
      }
      guard scenario != "empty", scenario != "health-connected-empty" else { return }
      for (index, day) in [1, 3, 6, 12, 20, 28, 50, 100, 200].enumerated() {
        let start = AppRuntime.calendar.date(byAdding: .day, value: -day, to: AppRuntime.now)!
          .addingTimeInterval(-3600)
        let active = Double(1500 + index * 30)
        let paused = AppRuntime.scenario == "paused" && index == 0
        let pauseSeconds = paused ? 90.0 : 0
        func wall(_ t: Double, end: Bool = false) -> Double {
          t + (paused && (end ? t > active / 2 : t >= active / 2) ? pauseSeconds : 0)
        }
        let partial = AppRuntime.scenario == "partial"
        let indoor = AppRuntime.scenario == "indoor" && index == 0
        let heart = (0..<Int(active / 5)).map { i in
          TimedValue(
            start: start.addingTimeInterval(wall(Double(i) * 5)),
            value: 140 + Double(index) + sin(Double(i) / 30) * 8)
        }
        let distances = (0..<100).map { i in
          TimedValue(
            start: start.addingTimeInterval(wall(Double(i) * active / 100)),
            end: start.addingTimeInterval(wall(Double(i + 1) * active / 100, end: true)), value: 50)
        }
        let route = (0..<500).map { i in
          let t = Double(i) / 499 * Double.pi * 2
          return RoutePoint(
            timestamp: start.addingTimeInterval(wall(Double(i) * active / 499)),
            latitude: 41.175 + sin(t) * 0.007157, longitude: 28.985 + cos(t) * 0.00951,
            altitude: 50 + sin(t) * 12, verticalAccuracy: 4, speed: 5000 / active)
        }
        func samples(_ base: Double, amplitude: Double) -> [TimedValue] {
          heart.enumerated().map { i, value in
            TimedValue(start: value.start, value: base + sin(Double(i) / 20) * amplitude)
          }
        }
        var run = RunData(
          id: UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index + 1))!,
          start: start, end: start.addingTimeInterval(active + pauseSeconds), duration: active,
          distanceMeters: partial && index == 0 ? nil : 5000, activeEnergyKcal: 382 + Double(index),
          source: AppRuntime.scenario == "mixed-source" && index.isMultiple(of: 3)
            ? "Fixture Garmin" : "Fixture Apple Watch", indoor: indoor,
          heartRate: partial && index < 2 ? [] : heart,
          distances: partial && index == 0 ? [] : distances,
          pauses: paused
            ? [
              Pause(
                start: start.addingTimeInterval(active / 2),
                end: start.addingTimeInterval(active / 2 + pauseSeconds))
            ] : [],
          route: indoor || (partial && index == 0) ? [] : route,
          dynamics: partial && index == 0
            ? [:]
            : [
              "HKQuantityTypeIdentifierRunningSpeed": samples(5000 / active, amplitude: 0.15),
              "HKQuantityTypeIdentifierRunningPower": samples(240, amplitude: 25),
              "HKQuantityTypeIdentifierRunningStrideLength": samples(1.1, amplitude: 0.05),
              "HKQuantityTypeIdentifierRunningGroundContactTime": samples(0.24, amplitude: 0.01),
              "HKQuantityTypeIdentifierRunningVerticalOscillation": samples(0.08, amplitude: 0.005),
            ])
        if !partial || index != 0 {
          run.totalEnergyKcal = 423 + Double(index)
        }
        if AppRuntime.scenario == "cadence" {
          if index == 0 {
            run.activeEnergyKcal = 287
            run.totalEnergyKcal = 331.96
            run.dynamics["HKQuantityTypeIdentifierStepCount"] = (0..<25).map { minute in
              TimedValue(start: start.addingTimeInterval(Double(minute) * 60),
                end: start.addingTimeInterval(Double(minute + 1) * 60), value: minute < 8 ? 172 : 171)
            }
          } else if index == 1 {
            run.averageCadenceStepsPerMinute = 168
          }
        }
        if scenario == "apple-zones" {
          let custom = index == 2
          let boundaries: [Double] = custom ? [90, 110, 125, 140, 155, 170, 185, 200] : [130, 145, 160, 175]
          let weights = custom ? Array(repeating: 1.0 / 9, count: 9) : [0.08, 0.28, 0.40, 0.20, 0.04]
          run.recordedHeartRateZones = RecordedHeartRateZones(
            source: custom ? .app : (index == 1 ? .user : .system),
            zones: (0..<weights.count).map { zone in
              RecordedHeartRateZone(index: zone + 1,
                lowerBoundBpm: zone == 0 ? nil : boundaries[zone - 1],
                upperBoundBpm: zone == boundaries.count ? nil : boundaries[zone],
                seconds: active * weights[zone])
            })
        }
        run.importedAt = run.end
        let row = try RecordedRun(run)
        if AppRuntime.scenario == "store" && index == 0 {
          let de = AppLanguage.current == .german
          let metrics = try JSONSerialization.jsonObject(with: JSONEncoder().encode(RunCalculator.metrics(run)))
          let report: [String: Any] = ["schemaVersion": 1, "language": AppLanguage.current.rawValue,
            "id": run.id.uuidString, "status": "complete", "metrics": metrics,
            "explanation": [
              "summary": de ? "Ein gleichmäßiger 5-km-Lauf mit aufgezeichneten Herzfrequenzdaten." : "A steady 5 km run with recorded heart-rate data.",
              "insights": [["title": de ? "Dein Tempo im Blick" : "Your pace in focus",
                "detail": de ? "Du hast die 5 km in 25 Minuten absolviert. Vergleiche ähnliche Läufe, um Veränderungen zu erkennen." : "You covered 5 km in 25 minutes. Compare similar runs to notice changes.",
                "evidence": ["distanceMeters", "movingSeconds"]]],
              "nextRun": de ? "Wähle ein angenehmes Tempo und berücksichtige, wie du dich fühlst." : "Choose a comfortable pace and consider how you feel."],
            "endurance": ["status": "available", "detail": de ? "Bedingungen und Belastung beeinflussen den Vergleich." : "Conditions and effort affect comparisons."],
            "missingData": [String](), "generatedAt": run.end.timeIntervalSinceReferenceDate]
          row.reportData = try JSONSerialization.data(withJSONObject: report)
        }
        context.insert(row)
      }
      for (day, value) in [(1, 45.8), (30, 44.9), (90, 44.0)] {
        context.insert(
          HealthMeasurement(
            id: UUID(), kind: "HKQuantityTypeIdentifierVO2Max", value: value,
            date: AppRuntime.calendar.date(byAdding: .day, value: -day, to: AppRuntime.now)!))
        context.insert(
          HealthMeasurement(
            id: UUID(), kind: "HKQuantityTypeIdentifierHeartRateRecoveryOneMinute",
            value: 30 + value / 10,
            date: AppRuntime.calendar.date(byAdding: .day, value: -day, to: AppRuntime.now)!))
      }
      context.insert(
        CloudSyncCheckpoint(key: "fixture-checkpoint", payloadDigest: "fixture-digest"))
      try context.save()
      _ = try context.fetch(FetchDescriptor<CloudSyncCheckpoint>())
    }
  }
#endif
