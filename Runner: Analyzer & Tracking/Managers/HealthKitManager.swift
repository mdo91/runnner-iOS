import CoreLocation
import Foundation
import HealthKit
import RunCore
import SwiftData

@MainActor final class HealthKitManager: ObservableObject {
  let healthStore = HKHealthStore()
  let isHealthDataAvailable = AppRuntime.isFixture || HKHealthStore.isHealthDataAvailable()
  @Published private(set) var hasFinishedInitialSync = AppRuntime.isFixture
  @Published var isSyncing = false
  @Published var status: String?
  @Published var didRequestAccess = AppRuntime.defaults.bool(forKey: "healthRequested")
  @Published var importedCount = 0
  private var context: ModelContext?
  private var observers: [HKQuery] = []
  private var needsAnotherSync = false
  private let summaryBackfillPendingKey = "healthWorkoutSummaryBackfillPending"
  private let summaryBackfillCursorKey = "healthWorkoutSummaryBackfillCursor"
  private let workoutMetricsBackfillVersionKey = "healthWorkoutMetricsBackfillVersion"
  private var workoutMetricsBackfillVersion: Int {
    // An iOS 26 import must still run the recorded-zone backfill after upgrading.
    if #available(iOS 27.0, *) { return 2 }
    return 1
  }
  private var workoutMetricsBackfillCursorKey: String { "healthWorkoutMetricsBackfillCursor.\(workoutMetricsBackfillVersion)" }
  #if DEBUG
    private var hasRunCadenceDiagnostic = false
    private var diagnosticWorkoutID: UUID?
  #endif
  var onLatestImported: ((UUID) -> Void)?
  private let quantityTypes: [(HKQuantityTypeIdentifier, HKUnit)] = [
    (.heartRate, HKUnit.count().unitDivided(by: .minute())), (.distanceWalkingRunning, .meter()),
    (.runningSpeed, HKUnit.meter().unitDivided(by: .second())), (.runningPower, .watt()),
    (.runningStrideLength, .meter()), (.runningGroundContactTime, .second()),
    (.runningVerticalOscillation, .meter()),
    (.workoutEffortScore, HKUnit(from: "appleEffortScore")),
  ]
  var readTypes: Set<HKObjectType> {
    Set(
      quantityTypes.compactMap { HKQuantityType.quantityType(forIdentifier: $0.0) } + [
        HKQuantityType(.stepCount),
        HKQuantityType.quantityType(forIdentifier: .activeEnergyBurned)!,
        HKQuantityType.quantityType(forIdentifier: .basalEnergyBurned)!,
        HKQuantityType.quantityType(forIdentifier: .vo2Max)!,
        HKQuantityType.quantityType(forIdentifier: .heartRateRecoveryOneMinute)!,
      ]
    )
    .union([HKObjectType.workoutType(), HKSeriesType.workoutRoute()])
  }
  func configure(_ context: ModelContext) {
    guard self.context == nil else { return }
    self.context = context
    if didRequestAccess { startObserving() }
  }
  func requestAccess() async {
    guard !AppRuntime.isFixture else { status = "HealthKitManager.Copy.healthAccessIsSimulatedForUITests.text".localized; return }
    guard isHealthDataAvailable else {
      status = "HealthKitManager.Copy.healthDataIsUnavailableOnThisDevice.text".localized
      return
    }
    do {
      try await healthStore.requestAuthorization(toShare: [], read: readTypes)
      didRequestAccess = true
      AppRuntime.defaults.set(true, forKey: "healthRequested")
      // A review can newly authorize types for workouts already behind the import anchor.
      // Keep a resumable backfill separate from the anchor so deletion events are not lost.
      AppRuntime.defaults.set(true, forKey: summaryBackfillPendingKey)
      AppRuntime.defaults.removeObject(forKey: summaryBackfillCursorKey)
      AppRuntime.defaults.removeObject(forKey: workoutMetricsBackfillVersionKey)
      AppRuntime.defaults.removeObject(forKey: workoutMetricsBackfillCursorKey)
      // Completion means the sheet finished. Apple intentionally does not disclose read authorization.
      startObserving()
      await sync()
    } catch { status = "HealthKitManager.Copy.healthAccessCouldNotBeRequestedYouCanTry.text".localized }
  }
  private func startObserving() {
    guard observers.isEmpty, isHealthDataAvailable else { return }
    for type in [HKObjectType.workoutType(), HKSeriesType.workoutRoute()] {
      let query = HKObserverQuery(sampleType: type, predicate: nil) {
        [weak self] _, completion, error in
        Task { @MainActor in
          if error == nil { await self?.sync() }
          completion()
        }
      }
      observers.append(query)
      healthStore.execute(query)
      healthStore.enableBackgroundDelivery(for: type, frequency: .immediate) { _, _ in }
    }
  }
  func sync() async {
    guard !AppRuntime.isFixture else { return }
    guard didRequestAccess, isHealthDataAvailable, let context else { return }
    guard !isSyncing else {
      needsAnotherSync = true
      return
    }
    isSyncing = true
    status = nil
    defer {
      #if DEBUG
        checkDiagnosticWorkoutSaved(in: context)
        reportRecordedZoneImport(in: context)
      #endif
      if !hasFinishedInitialSync { hasFinishedInitialSync = true }
      isSyncing = false
      if needsAnotherSync {
        needsAnotherSync = false
        Task { await sync() }
      }
    }
    do {
      #if DEBUG
        await runCadenceDiagnosticIfRequested()
      #endif
      var refreshed = Set<UUID>()
      let latest = try await workouts(limit: 1)
      if let first = latest.first {
        try await persist(first, context: context)
        refreshed.insert(first.uuid)
        onLatestImported?(first.uuid)
      }
      let checkpoint =
        try context.fetch(FetchDescriptor<HealthCheckpoint>()).first(where: { $0.key == "workouts" }
        ) ?? HealthCheckpoint(key: "workouts")
      if checkpoint.modelContext == nil { context.insert(checkpoint) }
      var anchor = checkpoint.anchor.flatMap {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
      }
      while !Task.isCancelled {
        let (added, deleted, next) = try await changes(anchor: anchor)
        for workout in added where workout.uuid != latest.first?.uuid {
          try await persist(workout, context: context)
          refreshed.insert(workout.uuid)
        }
        for object in deleted {
          let id = object.uuid
          context.insert(DeletedHealthRecord(id:id,kind:"run"))
          if let row = try context.fetch(
            FetchDescriptor<RecordedRun>(predicate: #Predicate { $0.id == id })
          ).first {
            context.delete(row)
          }
        }
        checkpoint.anchor = try NSKeyedArchiver.archivedData(
          withRootObject: next, requiringSecureCoding: true)
        try context.save()
        anchor = next
        importedCount += added.count
        if added.count + deleted.count < 40 { break }
      }
      // Samples and routes may arrive after the workout. Rehydrate recent runs on every foreground sync.
      for workout in try await workouts(limit: 12) where workout.uuid != latest.first?.uuid {
        try await persist(workout, context: context)
        refreshed.insert(workout.uuid)
      }
      try await backfillWorkoutMetrics(context)
      try await backfillWorkoutSummaries(context, alreadyRefreshed: refreshed)
      try await syncRoutes(context)
      try await syncMeasurements(context)
    } catch {
      #if DEBUG
        if diagnosticWorkoutID != nil {
          RecordedWorkoutCadence.writeDiagnostic("syncError=\(RecordedWorkoutCadence.diagnosticError(error))")
        }
      #endif
      status = "HealthKitManager.Copy.syncPausedYourSavedRunsRemainAvailablePullTo.text".localized
    }
  }
  private func backfillWorkoutSummaries(_ context: ModelContext, alreadyRefreshed: Set<UUID>) async throws {
    guard AppRuntime.defaults.bool(forKey: summaryBackfillPendingKey) else { return }
    let values = try await workouts(limit: HKObjectQueryNoLimit)
    let cursor = AppRuntime.defaults.string(forKey: summaryBackfillCursorKey).flatMap(UUID.init(uuidString:))
    // If the cursor workout was removed, restart safely; imports replace the same IDs.
    let first = cursor.flatMap { id in values.firstIndex { $0.uuid == id }.map { $0 + 1 } } ?? 0
    // Persist a cursor only after a bounded batch; interruption replays at most one batch.
    for offset in stride(from: first, to: values.count, by: 40) {
      let batch = values[offset..<min(offset + 40, values.count)]
      for workout in batch where !alreadyRefreshed.contains(workout.uuid) {
        try Task.checkCancellation()
        try await persist(workout, context: context)
      }
      if let last = batch.last { AppRuntime.defaults.set(last.uuid.uuidString, forKey: summaryBackfillCursorKey) }
      await Task.yield()
    }
    try Task.checkCancellation()
    AppRuntime.defaults.set(false, forKey: summaryBackfillPendingKey)
    AppRuntime.defaults.removeObject(forKey: summaryBackfillCursorKey)
  }

  private func backfillWorkoutMetrics(_ context: ModelContext) async throws {
    let defaults = AppRuntime.defaults
    let completedVersion = defaults.integer(forKey: workoutMetricsBackfillVersionKey)
    guard completedVersion < workoutMetricsBackfillVersion else { return }
    // Version 2 adds recorded zones only. Avoid expensive legacy sample queries for
    // every historical run when the previous metric migration already completed.
    let refreshLegacyMetrics = completedVersion < 1
    let values = try await workouts(limit: HKObjectQueryNoLimit).sorted {
      if $0.startDate != $1.startDate { return $0.startDate > $1.startDate }
      return $0.uuid.uuidString < $1.uuid.uuidString
    }
    let cursor = defaults.string(forKey: workoutMetricsBackfillCursorKey).flatMap(UUID.init(uuidString:))
    let first = cursor.flatMap { id in values.firstIndex { $0.uuid == id }.map { $0 + 1 } } ?? 0
    for offset in stride(from: first, to: values.count, by: 40) {
      let batch = values[offset..<min(offset + 40, values.count)]
      for workout in batch {
        try Task.checkCancellation()
        let id = workout.uuid
        let request = FetchDescriptor<RecordedRun>(predicate: #Predicate { $0.id == id })
        guard let row = try context.fetch(request).first, let previous = row.run else { continue }
        var enriched = previous
        if refreshLegacyMetrics && (previous.activeEnergyKcal == nil || previous.totalEnergyKcal == nil) {
          let energy = await RecordedWorkoutEnergy.read(workout, in: healthStore)
          applyEnergy(energy, to: &enriched, preserving: previous)
        }
        if refreshLegacyMetrics && (WorkoutSummaryMetrics.averageCadence(previous) == nil
          || previous.dynamics[RecordedWorkoutCadence.stepKey]?.isEmpty != false) {
          let cadence = try await RecordedWorkoutCadence.read(workout, pauses: previous.pauses, in: healthStore)
          cadence.apply(to: &enriched, preserving: previous)
        }
        let changedMetrics = enriched != previous
        enriched.recordedHeartRateZones = RecordedHeartRateZones.merging(
          RecordedWorkoutZones.read(workout), preserving: previous.recordedHeartRateZones)
        guard enriched != previous else { continue }
        // Enriching old history with zones must not change the new-chat default run.
        if changedMetrics { enriched.importedAt = Date() }
        try row.update(enriched)
      }
      try context.save()
      if let last = batch.last { defaults.set(last.uuid.uuidString, forKey: workoutMetricsBackfillCursorKey) }
      await Task.yield()
    }
    try Task.checkCancellation()
    completeMetricsBackfill()
  }

  private func completeMetricsBackfill() {
    AppRuntime.defaults.set(workoutMetricsBackfillVersion, forKey: workoutMetricsBackfillVersionKey)
    AppRuntime.defaults.removeObject(forKey: workoutMetricsBackfillCursorKey)
  }

  #if DEBUG
    /// Opt-in diagnostics report only import state and counts, never workout identifiers or samples.
    private func reportRecordedZoneImport(in context: ModelContext) {
      guard ProcessInfo.processInfo.environment["RUNNER_ZONE_DIAGNOSTICS"] == "1",
        let rows = try? context.fetch(FetchDescriptor<RecordedRun>()) else { return }
      var recorded = 0
      var heartRateSamplesPresent = false
      for row in rows {
        guard let run = row.run else { continue }
        if run.recordedHeartRateZones?.isValid == true { recorded += 1 }
        if !run.heartRate.isEmpty { heartRateSamplesPresent = true }
      }
      let supported: Bool
      if #available(iOS 27.0, *) { supported = true } else { supported = false }
      let complete = AppRuntime.defaults.integer(forKey: workoutMetricsBackfillVersionKey) >= workoutMetricsBackfillVersion
      let result = "RUNNER_RECORDED_ZONES supported=\(supported) cachedRuns=\(rows.count) recordedZoneRuns=\(recorded) heartRateSamplesPresent=\(heartRateSamplesPresent) backfillComplete=\(complete)\n"
      try? FileHandle.standardError.write(contentsOf: Data(result.utf8))
    }

    /// An opt-in physical-device check for one selected run. It prints no identifiers or samples.
    private func runCadenceDiagnosticIfRequested() async {
      guard !hasRunCadenceDiagnostic,
        let day = ProcessInfo.processInfo.environment["RUNNER_CADENCE_DIAGNOSTIC_DAY"]
      else { return }
      hasRunCadenceDiagnostic = true
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.dateFormat = "yyyy-MM-dd"
      guard let start = formatter.date(from: day),
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)
      else { RecordedWorkoutCadence.writeDiagnostic("outcome=invalid-day"); return }
      let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
        HKQuery.predicateForWorkouts(with: .running),
        HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate),
      ])
      do {
        let workouts = try await samples(type: HKObjectType.workoutType(), predicate: predicate)
          .compactMap { $0 as? HKWorkout }
          .filter { $0.startDate >= start && $0.startDate < end }
        let distanceType = HKQuantityType(.distanceWalkingRunning)
        let likelyMatch = workouts.filter { workout in
          let distance = workout.statistics(for: distanceType)?.sumQuantity()?.doubleValue(for: .meter())
            ?? workout.totalDistance?.doubleValue(for: .meter()) ?? 0
          return (4800...5200).contains(distance) && (29 * 60...34 * 60).contains(workout.duration)
        }
        guard let workout = workouts.count == 1 ? workouts.first : likelyMatch.count == 1 ? likelyMatch.first : nil
        else {
          RecordedWorkoutCadence.writeDiagnostic("outcome=\(workouts.isEmpty ? "missing-workout" : "ambiguous-workout")")
          return
        }
        diagnosticWorkoutID = workout.uuid
        let energy = await RecordedWorkoutEnergy.read(workout, in: healthStore, diagnostic: true)
        let active = energy.activeKilocalories.map { String(format: "%.1f", $0) } ?? "none"
        let total = energy.totalKilocalories.map { String(format: "%.1f", $0) } ?? "none"
        RecordedWorkoutCadence.writeDiagnostic("energyActiveKcal=\(active) energyTotalKcal=\(total)")
        _ = try? await RecordedWorkoutCadence.read(
          workout, pauses: workoutPauses(workout), in: healthStore, diagnostic: true)
      } catch {
        RecordedWorkoutCadence.writeDiagnostic(
          "outcome=query-failed errors=workout-lookup:\(RecordedWorkoutCadence.diagnosticError(error))")
      }
    }
    private func checkDiagnosticWorkoutSaved(in context: ModelContext) {
      guard let id = diagnosticWorkoutID else { return }
      diagnosticWorkoutID = nil
      let request = FetchDescriptor<RecordedRun>(predicate: #Predicate { $0.id == id })
      guard let run = (try? context.fetch(request))?.first?.run else {
        RecordedWorkoutCadence.writeDiagnostic("saved=missing")
        return
      }
      func formatted(_ value: Double?) -> String {
        value.map { String(format: "%.1f", $0) } ?? "none"
      }
      RecordedWorkoutCadence.writeDiagnostic("savedCadence=\(formatted(WorkoutSummaryMetrics.averageCadence(run))) savedActiveKcal=\(formatted(run.activeEnergyKcal)) savedTotalKcal=\(formatted(run.totalEnergyKcal))")
    }
  #endif

  private func workouts(limit: Int) async throws -> [HKWorkout] {
    try await samples(
      type: HKObjectType.workoutType(), predicate: HKQuery.predicateForWorkouts(with: .running),
      limit: limit) as? [HKWorkout] ?? []
  }
  private func samples(
    type: HKSampleType, predicate: NSPredicate?, limit: Int = HKObjectQueryNoLimit
  ) async throws -> [HKSample] {
    try await withCheckedThrowingContinuation { continuation in
      let query = HKSampleQuery(
        sampleType: type, predicate: predicate, limit: limit,
        sortDescriptors: [NSSortDescriptor(key: HKSampleSortIdentifierStartDate, ascending: false)]
      ) { _, values, error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: values ?? [])
        }
      }
      healthStore.execute(query)
    }
  }
  private func changes(anchor: HKQueryAnchor?) async throws -> (
    [HKWorkout], [HKDeletedObject], HKQueryAnchor
  ) {
    try await withCheckedThrowingContinuation { continuation in
      let query = HKAnchoredObjectQuery(
        type: HKObjectType.workoutType(), predicate: HKQuery.predicateForWorkouts(with: .running),
        anchor: anchor, limit: 40,
        resultsHandler: { _, added, deleted, next, error in
          if let error {
            continuation.resume(throwing: error)
          } else if let next {
            continuation.resume(returning: (added as? [HKWorkout] ?? [], deleted ?? [], next))
          } else {
            continuation.resume(throwing: ImportError.missingAnchor)
          }
        })
      healthStore.execute(query)
    }
  }
  private func applyEnergy(_ energy: RecordedWorkoutEnergy, to run: inout RunData, preserving previous: RunData?) {
    let active = energy.activeKilocalories ?? previous?.activeEnergyKcal
    run.activeEnergyKcal = active
    if let total = energy.totalKilocalories {
      run.totalEnergyKcal = total
    } else if let active, let previousActive = previous?.activeEnergyKcal,
      abs(active - previousActive) < 0.5, let previousTotal = previous?.totalEnergyKcal,
      previousTotal >= active {
      run.totalEnergyKcal = previousTotal
    } else {
      run.totalEnergyKcal = nil
    }
  }

  private func workoutPauses(_ workout: HKWorkout) -> [Pause] {
    var pauses: [Pause] = []
    var pauseStart: Date?
    for event in (workout.workoutEvents ?? []).sorted(by: {
      $0.dateInterval.start < $1.dateInterval.start
    }) {
      if event.type == .pause || event.type == .motionPaused {
        pauseStart = pauseStart ?? event.dateInterval.start
      }
      if event.type == .resume || event.type == .motionResumed, let start = pauseStart {
        pauses.append(Pause(start: start, end: event.dateInterval.start))
        pauseStart = nil
      }
    }
    if let pauseStart { pauses.append(Pause(start: pauseStart, end: workout.endDate)) }
    return pauses
  }

  private func optionalWorkoutSamples(type: HKSampleType, predicate: NSPredicate) async throws -> [HKSample] {
    do {
      return try await samples(type: type, predicate: predicate)
    } catch let error as HKError where [
      .errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorRequiredAuthorizationDenied, .errorNoData,
    ].contains(error.code) {
      return []
    }
  }

  private func persist(_ workout: HKWorkout, context: ModelContext) async throws {
    let predicate = HKQuery.predicateForObjects(from: workout)
    var values: [String: [TimedValue]] = [:]
    for (identifier, unit) in quantityTypes {
      let samples = try await optionalWorkoutSamples(
        type: HKQuantityType.quantityType(forIdentifier: identifier)!,
        predicate: identifier == .workoutEffortScore
          ? HKQuery.predicateForWorkoutEffortSamplesRelated(workout: workout, activity: nil) : predicate)
      values[identifier.rawValue] = (samples as? [HKQuantitySample] ?? []).map {
        TimedValue(start: $0.startDate, end: $0.endDate, value: $0.quantity.doubleValue(for: unit))
      }
    }
    let pauses = workoutPauses(workout)
    var route: [RoutePoint] = []
    let routes =
      try await optionalWorkoutSamples(type: HKSeriesType.workoutRoute(), predicate: predicate)
      as? [HKWorkoutRoute] ?? []
    for (index, sample) in routes.sorted(by: { $0.startDate < $1.startDate }).enumerated() {
      let points = try await routeLocations(sample)
      route += points.map {
        RoutePoint(
          timestamp: $0.timestamp, latitude: $0.coordinate.latitude,
          longitude: $0.coordinate.longitude, altitude: $0.altitude,
          horizontalAccuracy: $0.horizontalAccuracy, verticalAccuracy: $0.verticalAccuracy,
          speed: $0.speed >= 0 ? $0.speed : nil, segment: index)
      }
    }
    let heart = values.removeValue(forKey: HKQuantityTypeIdentifier.heartRate.rawValue) ?? []
    let distance =
      values.removeValue(forKey: HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue) ?? []
    func average(_ identifier: HKQuantityTypeIdentifier, unit: HKUnit) -> Double? {
      guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else { return nil }
      return workout.statistics(for: type)?.averageQuantity()?.doubleValue(for: unit)
    }
    let energy = await RecordedWorkoutEnergy.read(workout, in: healthStore)
    let cadence = (try? await RecordedWorkoutCadence.read(workout, pauses: pauses, in: healthStore))
      ?? RecordedWorkoutCadence()
    let weather = RecordedWorkoutWeather.parse(workout.metadata)
    let effort = values.removeValue(forKey: HKQuantityTypeIdentifier.workoutEffortScore.rawValue)?
      .sorted { $0.start > $1.start }.first?.value
    // Recovery is stored as observed post-workout pulses, never as an invented drop/rate.
    let recoveryPredicate = HKQuery.predicateForSamples(withStart: workout.endDate,
      end: workout.endDate.addingTimeInterval(120), options: [.strictStartDate])
    let recovery = (try? await samples(type: HKQuantityType.quantityType(forIdentifier: .heartRate)!,
      predicate: recoveryPredicate)) as? [HKQuantitySample] ?? []
    let postWorkoutHeartRate = recovery.map {
      TimedValue(start: $0.startDate, end: $0.endDate,
        value: $0.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute())))
    }
    var run = RunData(
      id: workout.uuid, start: workout.startDate, end: workout.endDate, duration: workout.duration,
      distanceMeters: workout.statistics(
        for: HKQuantityType.quantityType(forIdentifier: .distanceWalkingRunning)!)?.sumQuantity()?
        .doubleValue(for: .meter()) ?? workout.totalDistance?.doubleValue(for: .meter()),
      activeEnergyKcal: energy.activeKilocalories,
      source: workout.sourceRevision.source.name,
      sourceBundle: workout.sourceRevision.source.bundleIdentifier,
      indoor: workout.metadata?[HKMetadataKeyIndoorWorkout] as? Bool ?? false, heartRate: heart,
      distances: distance, pauses: pauses, route: route, dynamics: values,
      totalEnergyKcal: energy.totalKilocalories,
      recordedElevationGainMeters: (workout.metadata?[HKMetadataKeyElevationAscended] as? HKQuantity)?.doubleValue(for: .meter()),
      averagePowerWatts: average(.runningPower, unit: .watt()),
      perceivedEffort: effort,
      recordedAverageHeartRate: average(.heartRate, unit: HKUnit.count().unitDivided(by: .minute())),
      recordedMaxHeartRate: workout.statistics(for: HKQuantityType.quantityType(forIdentifier: .heartRate)!)?
        .maximumQuantity()?.doubleValue(for: HKUnit.count().unitDivided(by: .minute())),
      postWorkoutHeartRate: postWorkoutHeartRate.isEmpty ? nil : postWorkoutHeartRate,
      recordedHeartRateZones: RecordedWorkoutZones.read(workout),
      weatherTemperatureCelsius: weather.temperatureCelsius,
      weatherHumidityPercent: weather.humidityPercent)
    let id = workout.uuid
    if let row = try context.fetch(
      FetchDescriptor<RecordedRun>(predicate: #Predicate { $0.id == id })
    ).first {
      let previous = row.run
      run.perceivedEffort = run.perceivedEffort ?? previous?.perceivedEffort
      applyEnergy(energy, to: &run, preserving: previous)
      cadence.apply(to: &run, preserving: previous)
      run.recordedHeartRateZones = RecordedHeartRateZones.merging(
        run.recordedHeartRateZones, preserving: previous?.recordedHeartRateZones)
      // A refresh with identical workout data should preserve the saved revision and its analytics cache.
      let importedAt = run.importedAt
      run.importedAt = previous?.importedAt ?? importedAt
      run.firstImportedAt = previous?.firstImportedAt
      if run != previous {
        var withoutZoneEnrichment = run
        withoutZoneEnrichment.recordedHeartRateZones = previous?.recordedHeartRateZones
        if withoutZoneEnrichment != previous { run.importedAt = importedAt }
        try row.update(run)
      }
      if row.routeDeleted, !run.route.isEmpty { row.routeDeleted = false }
    } else {
      cadence.apply(to: &run, preserving: nil)
      context.insert(try RecordedRun(run))
    }
    if context.hasChanges { try context.save() }
  }
  private enum ImportError: Error { case missingAnchor }
  private func routeLocations(_ route: HKWorkoutRoute) async throws -> [CLLocation] {
    try await withCheckedThrowingContinuation { continuation in
      let buffer = RouteBuffer()
      let query = HKWorkoutRouteQuery(route: route) { _, locations, done, error in
        if let error {
          if buffer.fail() { continuation.resume(throwing: error) }
          return
        }
        if let points = buffer.append(locations ?? [], done: done) {
          continuation.resume(returning: points)
        }
      }
      healthStore.execute(query)
    }
  }
  private func syncRoutes(_ context: ModelContext) async throws {
    let checkpoint =
      try context.fetch(FetchDescriptor<HealthCheckpoint>()).first(where: { $0.key == "routes" })
      ?? HealthCheckpoint(key: "routes")
    if checkpoint.modelContext == nil { context.insert(checkpoint) }
    var anchor = checkpoint.anchor.flatMap {
      try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0)
    }
    while !Task.isCancelled {
      let (added, deleted, next): ([HKWorkoutRoute], [HKDeletedObject], HKQueryAnchor) =
        try await withCheckedThrowingContinuation { continuation in
          let query = HKAnchoredObjectQuery(
            type: HKSeriesType.workoutRoute(), predicate: nil, anchor: anchor, limit: 40,
            resultsHandler: { _, samples, deleted, next, error in
              if let error {
                continuation.resume(throwing: error)
              } else if let next {
                continuation.resume(
                  returning: (samples as? [HKWorkoutRoute] ?? [], deleted ?? [], next))
              } else {
                continuation.resume(throwing: ImportError.missingAnchor)
              }
            })
          healthStore.execute(query)
        }
      // Route updates can arrive for any historical run, not just the latest page.
      for route in added {
        let dates = HKQuery.predicateForSamples(
          withStart: route.startDate.addingTimeInterval(-1),
          end: route.endDate.addingTimeInterval(1), options: [])
        let predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
          dates, HKQuery.predicateForWorkouts(with: .running),
        ])
        for workout in try await samples(type: HKObjectType.workoutType(), predicate: predicate)
          as? [HKWorkout] ?? []
        { try await persist(workout, context: context) }
      }
      if !deleted.isEmpty {
        // A deleted route does not expose its workout ID. Reconcile cached outdoor runs conservatively.
        for row in try context.fetch(FetchDescriptor<RecordedRun>())
        where row.run?.route.isEmpty == false {
          let id = row.id
          let predicate = HKQuery.predicateForObject(with: id)
          if let workout = try await samples(
            type: HKObjectType.workoutType(), predicate: predicate, limit: 1
          ).first as? HKWorkout {
            try await persist(workout, context: context)
            if row.run?.route.isEmpty == true { row.routeDeleted = true }
          }
        }
      }
      checkpoint.anchor = try NSKeyedArchiver.archivedData(
        withRootObject: next, requiringSecureCoding: true)
      try context.save()
      anchor = next
      if added.count + deleted.count < 40 { break }
    }
  }
  private func syncMeasurements(_ context: ModelContext) async throws {
    let kinds: [(HKQuantityTypeIdentifier, HKUnit)] = [
      (.vo2Max, HKUnit(from: "ml/kg*min")),
      (.heartRateRecoveryOneMinute, HKUnit.count().unitDivided(by: .minute())),
    ]
    for (kind, unit) in kinds {
      let type = HKQuantityType.quantityType(forIdentifier: kind)!
      let key = "measurement-" + kind.rawValue
      let checkpoint = try context.fetch(FetchDescriptor<HealthCheckpoint>()).first { $0.key == key } ?? HealthCheckpoint(key:key)
      if checkpoint.modelContext == nil { context.insert(checkpoint) }
      var anchor = checkpoint.anchor.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass:HKQueryAnchor.self,from:$0) }
      while !Task.isCancelled {
        let (values,deleted,next): ([HKQuantitySample],[HKDeletedObject],HKQueryAnchor) = try await withCheckedThrowingContinuation { continuation in
          let query = HKAnchoredObjectQuery(type:type,predicate:nil,anchor:anchor,limit:100) { _, samples, deleted, next, error in
            if let error { continuation.resume(throwing:error) }
            else if let next { continuation.resume(returning:(samples as? [HKQuantitySample] ?? [],deleted ?? [],next)) }
            else { continuation.resume(throwing:ImportError.missingAnchor) }
          }
          healthStore.execute(query)
        }
        for value in values {
          let id = value.uuid
          if let row = try context.fetch(FetchDescriptor<HealthMeasurement>(predicate:#Predicate { $0.id == id })).first {
            row.value = value.quantity.doubleValue(for:unit); row.date = value.endDate
          } else {
            context.insert(HealthMeasurement(id:id,kind:kind.rawValue,value:value.quantity.doubleValue(for:unit),date:value.endDate))
          }
        }
        for value in deleted {
          let id = value.uuid
          context.insert(DeletedHealthRecord(id:id,kind:"measurement"))
          if let row = try context.fetch(FetchDescriptor<HealthMeasurement>(predicate:#Predicate { $0.id == id })).first { context.delete(row) }
        }
        checkpoint.anchor = try NSKeyedArchiver.archivedData(withRootObject:next,requiringSecureCoding:true)
        try context.save(); anchor = next
        if values.count + deleted.count < 100 { break }
      }
    }
    try context.save()
  }
}

private final class RouteBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var points: [CLLocation] = []
  private var finished = false
  func append(_ values: [CLLocation], done: Bool) -> [CLLocation]? {
    lock.lock()
    defer { lock.unlock() }
    guard !finished else { return nil }
    points += values
    if done {
      finished = true
      return points
    }
    return nil
  }
  func fail() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !finished else { return false }
    finished = true
    return true
  }
}
