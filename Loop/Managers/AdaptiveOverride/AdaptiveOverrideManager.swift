//
//  AdaptiveOverrideManager.swift
//  Loop
//
//  Runs the adaptive override layer in real time.
//
//  Every 5 minutes (and when Apple Health records a new workout or sleep sample):
//   - works out which signals are active (exercise, sleep, site age/location, HRV,
//     resting heart rate, wrist temperature, quick logs, weekend)
//   - estimates recent overall sensitivity from fasting hours
//   - checks for a possible site failure
//   - applies a bounded Loop custom override (or only suggests it, in suggest mode)
//   - sends pre-bolus reminders around your usual meal times
//
//  Once a day it re-learns from the last 30 days, learns meal habits, and runs the
//  effectiveness check. Once a week it suggests settings changes and sends a report.
//
//  The override is a normal Loop custom override: it shows in the app, in Nightscout and
//  in override history, and you can cancel it at any time. It expires after an hour and
//  is refreshed while wanted, so if this layer stops, Loop returns to your normal settings.
//

import Foundation
import HealthKit
import LoopKit
import UserNotifications
import CoreMotion
import Security
import os.log

extension Notification.Name {
    static let adaptiveOverrideStatusDidChange = Notification.Name("com.loopkit.Loop.AdaptiveOverride.statusDidChange")
    static let adaptiveOverrideReportsDidChange = Notification.Name("com.loopkit.Loop.AdaptiveOverride.reportsDidChange")
}

struct AOStatus: Equatable {
    var updatedAt: Date?
    var activeSignals: [AOSignal] = []
    var autosens: Double = 1.0
    var autosensHours = 0
    var appliedScale: Double?
    var lastDecision: String = "Not run yet"
    var siteFailureSuspected = false
    /// e.g. "Ride home likely around 6:00 PM (78%)" or "Probably a quiet day (70%)".
    var dayForecast: String?
    /// When Claude sets the percentage: its latest answer and reason, or why there's none.
    var claude: String?
}

final class AdaptiveOverrideManager {

    /// Set at app launch so the settings screen can reach it.
    private(set) static weak var shared: AdaptiveOverrideManager?

    private let healthStore: HKHealthStore
    private let glucoseStore: GlucoseStore
    private let doseStore: DoseStore
    private let carbStore: CarbStore?
    private let loopManager: LoopDataManager
    private let history: AOHealthHistoryReader
    private let reportStore = AOReportStore()
    private var isGeneratingReport = false
    private var lastScheduledReportAttempt: Date?
    private let defaults: UserDefaults
    private let log = OSLog(category: "AdaptiveOverrideManager")

    private var rules = AOSignalRules()
    private let overrideLifetime: TimeInterval = 60 * 60
    private let refreshWhenRemaining: TimeInterval = 20 * 60
    private let updateInterval: TimeInterval = 5 * 60
    private let learningLookback: TimeInterval = 30 * 24 * 3600
    private let relearnInterval: TimeInterval = 24 * 3600
    private let weeklyInterval: TimeInterval = 7 * 24 * 3600
    private let siteAlertCooldown: TimeInterval = 3 * 3600

    private var timer: Timer?
    private let motion = AOMotionActivityReader()
    private let pedometer = CMPedometer()
    /// Target floor wanted by the latest update (used when building / refreshing our override).
    private var desiredTargetFloor: Double?
    /// Lowered target range after a food purchase. Never set together with a floor.
    private var desiredLoweredTarget: ClosedRange<Double>?
    private var observerQueries: [HKObserverQuery] = []
    /// When the update in progress started, nil when none is. One that has run longer than
    /// `stuckAfter` is taken to be stuck (some read never answered): a new update may start, and
    /// the stuck one is no longer allowed to apply anything (`generation` has moved on).
    private var runningSince: Date?
    private var generation = 0
    private let stuckAfter: TimeInterval = 4 * 60
    /// Daily learning reads 30 days of Health and can outlast the update that started it; this
    /// keeps a second one from starting while the first is still going.
    private var relearnStartedAt: Date?
    /// "Ask Claude now": the next update asks whether or not there's a reason.
    private var askClaudeAnyway = false
    private var lastHealthReadings: HealthReadings?
    private var physiologyCache: (fetchedAt: Date, hrv: [AOMetricSample], rhr: [AOMetricSample], temp: [AOMetricSample])?

    private(set) var status = AOStatus() {
        didSet {
            guard status != oldValue else { return }
            DispatchQueue.main.async { NotificationCenter.default.post(name: .adaptiveOverrideStatusDidChange, object: self) }
        }
    }

    init(healthStore: HKHealthStore, glucoseStore: GlucoseStore, doseStore: DoseStore, carbStore: CarbStore? = nil,
         loopManager: LoopDataManager, defaults: UserDefaults = .appGroup ?? .standard) {
        self.healthStore = healthStore
        self.glucoseStore = glucoseStore
        self.doseStore = doseStore
        self.carbStore = carbStore
        self.history = AOHealthHistoryReader(healthStore: healthStore)
        self.loopManager = loopManager
        self.defaults = defaults
        Self.shared = self
    }

    // MARK: - Persistent state

    private enum Key: String {
        case config, factors, snapshot, ownSyncIdentifier, enabledAt, logs, manualSites, ticks, habits
        case suggestions, report, lastWeeklyAt, siteAlerts, remindedHabits, effectivenessNotes, lastSuggestedScale
        case todProfile, workoutHabits, workoutPrepUntil, typicalIOB, daySummaries
        case reportSettings, lastReportBoundary, motionSessions, usualBedtime
        case claudeAnswer, claudeError, claudePace, deepReduction, nightIncreasesReset
        var full: String { "com.loopkit.Loop.AdaptiveOverride." + rawValue }
    }

    private func load<T: Decodable>(_ key: Key, as type: T.Type) -> T? {
        defaults.data(forKey: key.full).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private func save<T: Encodable>(_ value: T?, _ key: Key) {
        if let value { defaults.set(try? JSONEncoder().encode(value), forKey: key.full) }
        else { defaults.removeObject(forKey: key.full) }
    }

    var config: AOConfig {
        get { load(.config, as: AOConfig.self) ?? AOConfig() }
        set {
            let old = config
            save(newValue, .config)
            if newValue.enabled && !old.enabled {
                // Starting fresh: record when, so the effectiveness check has a before/after.
                save(Date(), .enabledAt)
                save(nil as AOBaselineSnapshot?, .snapshot)
                save(nil as AOLearnedFactors?, .factors)
                requestHealthAuthorization()
                if newValue.useMotionDetection { motion.requestAuthorization() }
            }
            Task { await update() }
        }
    }

    private(set) var learnedFactors: AOLearnedFactors {
        get { load(.factors, as: AOLearnedFactors.self) ?? .neutral }
        set { save(newValue, .factors) }
    }

    var enabledAt: Date? { load(.enabledAt, as: Date.self) }
    var mealHabits: [AOMealHabit] { load(.habits, as: [AOMealHabit].self) ?? [] }
    var timeOfDayProfile: AOTimeOfDayProfile {
        var profile = load(.todProfile, as: AOTimeOfDayProfile.self) ?? AOTimeOfDayProfile()
        profile.apply(config.learningStrength)
        return profile
    }
    var workoutHabits: [AOWorkoutHabit] { load(.workoutHabits, as: [AOWorkoutHabit].self) ?? [] }
    var workoutPrepUntil: Date? { load(.workoutPrepUntil, as: Date.self) }
    private var typicalIOB: [Int: Double] { load(.typicalIOB, as: [Int: Double].self) ?? [:] }

    /// "Workout soon": less insulin and a higher target for the next 90 minutes (or until a workout is recorded).
    func startWorkoutPrep(at date: Date = Date()) {
        save(date.addingTimeInterval(config.workoutPrepDuration), .workoutPrepUntil)
        Task { await update() }
    }

    func cancelWorkoutPrep() {
        save(nil as Date?, .workoutPrepUntil)
        Task { await update() }
    }
    var suggestions: AOSettingsSuggestions { load(.suggestions, as: AOSettingsSuggestions.self) ?? AOSettingsSuggestions() }
    // MARK: - Weekly reports

    var reportSettings: AOReportSettings {
        get { load(.reportSettings, as: AOReportSettings.self) ?? AOReportSettings() }
        set { save(newValue, .reportSettings) }
    }

    /// Saved reports, newest first.
    var reports: [AOReport] { reportStore.all() }

    func deleteReport(_ id: UUID) {
        reportStore.delete(id)
        postReportsChanged()
    }

    private func postReportsChanged() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: .adaptiveOverrideReportsDidChange, object: self) }
    }

    /// "Generate now": the 7 days up to now.
    func generateReportNow() async throws -> AOReport? {
        await requestReportAuthorization()
        return try await generateReport(trigger: .manual, end: Date(), strict: false)
    }

    private func requestReportAuthorization() async {
        let types = Self.healthReadTypes
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            healthStore.requestAuthorization(toShare: nil, read: types) { _, _ in continuation.resume() }
        }
    }

    /// Weekly, on the chosen day (default Monday from 7am): the 7 days before that day's midnight.
    /// If Health is locked (phone locked), it tries again on a later update.
    private func generateScheduledReportIfDue(now: Date) async {
        let settings = reportSettings
        guard settings.automatic, let boundary = settings.dueBoundary(now: now, calendar: rules.calendar) else { return }
        if let last = load(.lastReportBoundary, as: Date.self), last >= boundary { return }
        if let attempt = lastScheduledReportAttempt, now.timeIntervalSince(attempt) < 30 * 60 { return }
        lastScheduledReportAttempt = now
        do {
            let report = try await generateReport(trigger: .scheduled, end: boundary, strict: true)
            save(boundary, .lastReportBoundary)
            if let report, settings.notify {
                var body = report.headline + "."
                if let top = report.suggestions.first { body += " Top suggestion: \(top.title)." }
                await notify(id: "AdaptiveOverride.report", title: "Your weekly report is ready", body: body)
            }
        } catch {
            log.error("Weekly report failed, will retry: %{public}@", String(describing: error))
        }
    }

    @discardableResult
    func generateReport(trigger: AOReport.Trigger, end: Date, strict: Bool) async throws -> AOReport? {
        guard !isGeneratingReport else { return nil }
        isGeneratingReport = true
        defer { isGeneratingReport = false }

        let start = end.addingTimeInterval(-7 * 24 * 3600)
        let from = end.addingTimeInterval(-29 * 24 * 3600)
        async let glucoseTask = historyGlucose(start: from, end: end, strict: strict)
        async let dosesTask = historyDoses(start: from.addingTimeInterval(-8 * 3600), end: end, strict: strict)
        async let carbsTask = historyCarbs(start: start.addingTimeInterval(-3600), end: end)
        async let workoutsTask = fetchWorkouts(start: from, end: end)
        async let sleepTask = fetchSleep(start: from.addingTimeInterval(-24 * 3600), end: end)
        async let pumpSitesTask = fetchPumpSiteChanges(since: from.addingTimeInterval(-4 * 24 * 3600))
        let (glucose, doses, carbs, workouts, sleep) = try await (glucoseTask, dosesTask, carbsTask, workoutsTask, sleepTask)
        let pumpSites = (try? await pumpSitesTask) ?? []

        let isfFn: (Date) -> Double? = { [weak self] in self?.isf(at: $0) }
        let basalFn: (Date) -> Double? = { [weak self] in self?.basal(at: $0) }
        let meals = AOMealDetector().meals(glucose: glucose, doses: doses)
        var settingsSuggestions = AOSettingsSuggestions(generatedAt: end)
        settingsSuggestions.isf = AOSettingsTuner().suggestISF(glucose: glucose, doses: doses, meals: meals, isf: isfFn, basal: basalFn, now: end)

        let oref = OrefDosingSettings.current.mode
        let algorithm = oref == .active ? "OpenAPS" : (oref == .shadow ? "Loop (OpenAPS shadow)" : "Loop")
        let config = self.config
        let input = AOReportInput(
            start: start, end: end, glucose: glucose, doses: doses, carbs: carbs,
            workouts: workouts,
            nights: rules.nights(from: sleep),
            siteChanges: mergeSiteChanges(pump: pumpSites, manual: manualSiteChanges),
            ticks: ticks, siteAlerts: siteAlerts, effectivenessNotes: effectivenessNotes,
            settingsSuggestions: settingsSuggestions,
            scheduledBasal: basalFn,
            carbRatio: { [weak self] in self?.loopManager.settings.carbRatioSchedule?.value(at: $0) },
            algorithm: algorithm,
            adaptiveEnabled: config.enabled,
            adaptiveMode: config.mode == .automatic ? "Automatic" : "Suggest",
            calendar: rules.calendar)
        guard let report = AOReportAnalyzer().make(input, trigger: trigger, now: Date()) else { return nil }
        reportStore.save(report)
        postReportsChanged()
        return report
    }

    // MARK: - History (Loop's store has 7 days; older comes from Apple Health)

    /// With `strict`, a Health failure (e.g. phone locked) throws instead of returning only recent data.
    func historyGlucose(start: Date, end: Date, strict: Bool = false) async throws -> [AOGlucosePoint] {
        let local = try await glucoseStore.getGlucoseSamples(start: start, end: end).map(Self.point)
        let firstLocal = local.map(\.date).min() ?? end
        guard firstLocal > start.addingTimeInterval(30 * 60) else { return local }
        do {
            return AOHistoryMerge.glucose(local: local, health: try await history.glucose(start: start, end: firstLocal))
        } catch {
            if strict { throw error }
            return local
        }
    }

    func historyDoses(start: Date, end: Date, strict: Bool = false) async throws -> [AOInsulinDose] {
        let local = try await doseStore.getDoses(start: start, end: end).map(Self.dose)
        let firstLocal = local.map(\.start).min() ?? end
        guard firstLocal > start.addingTimeInterval(30 * 60) else { return local }
        do {
            return AOHistoryMerge.doses(local: local, health: try await history.insulin(start: start, end: firstLocal))
        } catch {
            if strict { throw error }
            return local
        }
    }

    private func historyCarbs(start: Date, end: Date) async throws -> [AOCarbEntry] {
        var local: [AOCarbEntry] = []
        if let carbStore {
            local = ((try? await carbStore.getCarbEntries(start: start, end: end)) ?? [])
                .map { AOCarbEntry(date: $0.startDate, grams: $0.quantity.doubleValue(for: .gram())) }
        }
        let firstLocal = local.map(\.date).min() ?? end
        guard firstLocal > start.addingTimeInterval(30 * 60) else { return local }
        let older = (try? await history.carbs(start: start, end: firstLocal)) ?? []
        return AOHistoryMerge.carbs(local: local, health: older)
    }
    var effectivenessNotes: [String] { load(.effectivenessNotes, as: [String].self) ?? [] }
    var logs: [AOLogEntry] { load(.logs, as: [AOLogEntry].self) ?? [] }
    var manualSiteChanges: [AOSiteChange] { load(.manualSites, as: [AOSiteChange].self) ?? [] }
    private var ticks: [AOTickRecord] { load(.ticks, as: [AOTickRecord].self) ?? [] }
    private var siteAlerts: [Date] { load(.siteAlerts, as: [Date].self) ?? [] }

    private var ownSyncIdentifier: UUID? {
        get { defaults.string(forKey: Key.ownSyncIdentifier.full).flatMap(UUID.init(uuidString:)) }
        set { defaults.set(newValue?.uuidString, forKey: Key.ownSyncIdentifier.full) }
    }

    // MARK: - Quick logs

    func addLog(_ kind: AOLogKind, at date: Date = Date()) {
        var all = logs.filter { $0.date > date.addingTimeInterval(-60 * 24 * 3600) }
        all.append(AOLogEntry(kind: kind, date: date))
        save(all, .logs)
        Task { await update() }
    }

    /// Log a site change (optionally with body location). If the pump already recorded a
    /// change within 3 hours, the location is attached to that one instead.
    func logSiteChange(location: String?, at date: Date = Date()) {
        var all = manualSiteChanges.filter { $0.date > date.addingTimeInterval(-120 * 24 * 3600) }
        all.append(AOSiteChange(date: date, location: location?.trimmingCharacters(in: .whitespaces)))
        save(all, .manualSites)
        Task { await update() }
    }

    /// Body locations you've used before, most recent first.
    var knownSiteLocations: [String] {
        var seen = Set<String>(), result: [String] = []
        for s in manualSiteChanges.reversed() {
            if let l = s.location, !l.isEmpty, seen.insert(l.lowercased()).inserted { result.append(l) }
        }
        return result
    }

    func setSignal(_ signal: AOSignal, enabled: Bool) {
        var c = config
        if enabled { c.disabledSignals.remove(signal) } else { c.disabledSignals.insert(signal) }
        config = c
    }

    // MARK: - Lifecycle

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: updateInterval, repeats: true) { [weak self] _ in
            Task { await self?.update() }
        }
        let observedTypes: [HKSampleType] = [HKObjectType.workoutType(), HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!]
        for type in observedTypes {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { [weak self] _, completion, error in
                if error == nil { Task { await self?.update() } }
                completion()
            }
            healthStore.execute(query)
            observerQueries.append(query)
        }
        Task { await update() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        observerQueries.forEach { healthStore.stop($0) }
        observerQueries = []
    }

    static var healthReadTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = [HKObjectType.workoutType(), HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!]
        types.formUnion(AOHealthHistoryReader.readTypes)
        for id in [HKQuantityTypeIdentifier.heartRateVariabilitySDNN, .restingHeartRate, .appleSleepingWristTemperature, .stepCount] {
            if let t = HKObjectType.quantityType(forIdentifier: id) { types.insert(t) }
        }
        return types
    }

    func requestHealthAuthorization() {
        healthStore.requestAuthorization(toShare: nil, read: Self.healthReadTypes) { [log] _, error in
            if let error { log.error("Health authorization failed: %{public}@", String(describing: error)) }
        }
    }

    // MARK: - Schedules

    private func isf(at date: Date) -> Double? {
        loopManager.settings.insulinSensitivitySchedule?.quantity(at: date).doubleValue(for: .milligramsPerDeciliter)
    }

    private func basal(at date: Date) -> Double? {
        loopManager.settings.basalRateSchedule?.value(at: date)
    }

    /// Your current settings, for showing what each dosing strength level would do.
    func dosingStrengthPreviewInputs(at date: Date = Date()) -> DosingStrengthPreview.Inputs? {
        let settings = loopManager.settings
        guard let isf = isf(at: date), isf > 0, let basal = basal(at: date),
              let range = settings.glucoseTargetRangeSchedule?.quantityRange(at: date),
              let maxBolus = settings.maximumBolus, let maxBasal = settings.maximumBasalRatePerHour else { return nil }
        let low = range.lowerBound.doubleValue(for: .milligramsPerDeciliter)
        let high = range.upperBound.doubleValue(for: .milligramsPerDeciliter)
        return DosingStrengthPreview.Inputs(isf: isf, targetLow: low, targetMid: (low + high) / 2,
                                            basal: basal, maxBolus: maxBolus, maxBasal: maxBasal)
    }

    // MARK: - Real-time update

    /// Runs one update. Returns false if it didn't run because another update is in progress.
    @discardableResult
    func update(now: Date = Date()) async -> Bool {
        if let since = runningSince {
            guard Date().timeIntervalSince(since) >= stuckAfter else { return false }
            log.error("Previous update stuck since %{public}@; starting a new one", String(describing: since))
        }
        generation += 1
        let myGeneration = generation
        runningSince = Date()
        defer { if generation == myGeneration { runningSince = nil } }
        // Proactive suggestions keep their own pace; they never hold up or change an update.
        Task { await AOOutlookCenter.shared.tick() }
        // Which step the update is on, so a failure can say what it was doing.
        var step = "starting"

        await AOTimeLimit.run(seconds: 60, fallback: ()) { [weak self] () async -> Void in
            guard let self else { return }
            await self.generateScheduledReportIfDue(now: now)
        }
        await AOTimeLimit.run(seconds: 60, fallback: ()) { [weak self] () async -> Void in
            await DosingStrengthAutoTune.runIfDue(now: now) { [weak self] start, end in
                try await self?.historyGlucose(start: start, end: end) ?? []
            }
        }

        let config = self.config
        do {
            if !defaults.bool(forKey: Key.nightIncreasesReset.full) {
                // Once: before increases also apply overnight (see `resetNightIncreases`).
                var profile = timeOfDayProfile
                profile.resetNightIncreases()
                save(profile, .todProfile)
                defaults.set(true, forKey: Key.nightIncreasesReset.full)
            }
            if config.enabled && now.timeIntervalSince(learnedFactors.learnedAt) > relearnInterval {
                // Daily learning is optional for this update: if it fails or is slow, the patterns
                // learned before are used and it's tried again next time.
                step = "learning"
                var outcome: Result<Void, Error> = .success(())
                if relearnStartedAt.map({ now.timeIntervalSince($0) >= 30 * 60 }) ?? true {
                    relearnStartedAt = now
                    outcome = await AOTimeLimit.run(seconds: 120, fallback: .failure(AOTimeLimit.TimedOut())) { [weak self] () async -> Result<Void, Error> in
                        guard let self else { return .success(()) }
                        defer { self.relearnStartedAt = nil }
                        do { try await self.relearn(now: now); return .success(()) } catch { return .failure(error) }
                    }
                }
                if case .failure(let error) = outcome {
                    // Learning needs the full history: when Health is locked it waits until the phone is unlocked.
                    log.default("Learning postponed: %{public}@", Self.describeError(error))
                }
            }

            let dayAgo = now.addingTimeInterval(-24 * 3600)
            // Glucose and insulin are essential: without them the update stops (and says why).
            step = "reading glucose"
            let glucoseSamples: [StoredGlucoseSample] = try await AOTimeLimit.run(seconds: 30) { [glucoseStore] () async throws -> [StoredGlucoseSample] in
                try await glucoseStore.getGlucoseSamples(start: dayAgo.addingTimeInterval(-3600), end: now)
            }
            step = "reading insulin"
            let rawDoses: [DoseEntry] = try await AOTimeLimit.run(seconds: 30) { [doseStore] () async throws -> [DoseEntry] in
                try await doseStore.getDoses(start: dayAgo.addingTimeInterval(-4 * 3600), end: now)
            }
            step = "reading activity"
            let live = await fetchLiveContext(start: dayAgo.addingTimeInterval(-rules.exerciseLateWindow), now: now)
            step = "working out the adjustment"
            let baseContext = live.context
            let healthStale = AOHealthFreshness.isStale(readAt: live.healthReadAt, motionReadable: baseContext.motionReadable, now: now)

            let glucose = glucoseSamples.map(Self.point)
            let doses = rawDoses.map(Self.dose)
            var context = baseContext
            context.meals = AOMealDetector().meals(glucose: glucose, doses: doses)
            // Worked out once a day when learning: the live context only has a day and a half of steps.
            context.usualBedtime = load(.usualBedtime, as: Double.self)

            let activeAll = rules.activeSignals(at: now, context: context)
            // With OpenAPS dosing, only the activity parts and (if on) the time-of-day profile run:
            // OpenAPS's own sensitivity detection covers the rest, and it can't see a ride coming.
            let orefActive = OrefDosingSettings.isActive
            let activitySignals: Set<AOSignal> = [.exerciseEarly, .exerciseLate, .recentMovement]
            var active = Set(activeAll.keys).subtracting(config.disabledSignals)
            if orefActive { active = active.intersection(activitySignals) }
            // Stuck high: worked out from glucose and insulin on board, not from the context.
            if !orefActive, !config.disabledSignals.contains(.stuckHigh) {
                let stuck = AOStuckHighDetector()
                let hour = rules.calendar.component(.hour, from: now)
                if stuck.activeStretch(now: now, glucose: glucose, doses: doses,
                                       requiredIOB: stuck.requiredIOB(typical: typicalIOB[hour])) != nil {
                    active.insert(.stuckHigh)
                }
            }

            let recentBuckets = AOBucketBuilder(rules: rules).build(glucose: glucose, doses: doses, context: context, start: dayAgo, end: now)
            let autosens = AOAutosens().estimate(buckets: recentBuckets, now: now,
                                                 isf: { [weak self] in self?.isf(at: $0) },
                                                 basal: { [weak self] in self?.basal(at: $0) })

            let siteFailure = config.siteFailureAlerts && AOSiteFailureDetector().suspected(
                now: now, glucose: glucose, doses: doses,
                scheduledBasalUnits: (basal(at: now) ?? 0) * 2, meals: context.meals)

            let current = loopManager.settings.scheduleOverride.flatMap { $0.hasFinished(relativeTo: now) ? nil : $0 }
            let ownActive = current.flatMap { $0.syncIdentifier == ownSyncIdentifier ? $0 : nil }

            // New strategies: time-of-day profile, workout prep, post-exercise target, stacking guard.
            var extras: [(reason: String, factor: Double)] = []
            var targetFloor: Double?
            func raiseTarget(_ value: Double) { targetFloor = max(targetFloor ?? 0, value) }
            if config.useTimeOfDayProfile && (!orefActive || config.learnedPatternsInOpenAPS) {
                extras.append((reason: "Time of day", factor: timeOfDayProfile.factor(at: now, calendar: rules.calendar)))
            }
            let workoutStartedRecently = context.workouts.contains { $0.end > now.addingTimeInterval(-config.postExerciseWindow) }
            var prep = false
            if let until = workoutPrepUntil {
                if now < until && !context.workouts.contains(where: { $0.end > until.addingTimeInterval(-config.workoutPrepDuration) }) {
                    prep = true
                } else {
                    save(nil as Date?, .workoutPrepUntil)
                }
            }
            if !prep && config.autoWorkoutPrep {
                prep = AOWorkoutHabitLearner(calendar: rules.calendar).prepActive(habits: workoutHabits, workouts: context.workouts, now: now)
            }
            if prep {
                extras.append((reason: "Workout soon", factor: config.workoutPrepScale))
                if config.prepRaisesTarget { raiseTarget(config.workoutPrepTargetMgdl) }
            }
            if config.postExerciseTarget && workoutStartedRecently {
                raiseTarget(config.postExerciseTargetMgdl)
            }

            // What kind of day is this? Learned from recent weeks, updated by today's movement.
            var dayForecast: String?
            let dayModel = AODayModel(history: daySummaries, calendar: rules.calendar)
            let dayStart = rules.calendar.startOfDay(for: now)
            func minute(_ d: Date) -> Int { Int(d.timeIntervalSince(dayStart) / 60) }
            let todaysRides = context.workouts.filter { $0.start >= dayStart && $0.duration >= 15 * 60 }
            let morningRide = todaysRides.contains { dayModel.morningWindow.contains(minute($0.start)) }
            let afternoonRide = todaysRides.contains { minute($0.start) >= dayModel.afternoonWindow.lowerBound }
            if config.predictRideHome, !prep,
               let forecast = dayModel.rideHomeForecast(now: now, morningRideToday: morningRide, afternoonRideStarted: afternoonRide) {
                let time = DateFormatter.localizedString(from: forecast.window.start.addingTimeInterval(60 * 60), dateStyle: .none, timeStyle: .short)
                dayForecast = "Ride home likely around \(time) (\(Int((forecast.probability * 100).rounded()))%)"
                if forecast.probability >= 0.6 && forecast.window.contains(now) {
                    extras.append((reason: "Ride home likely", factor: config.workoutPrepScale))
                    if config.prepRaisesTarget { raiseTarget(config.workoutPrepTargetMgdl) }
                    prep = true
                }
            }
            if config.quietDayAdjustment, !orefActive, todaysRides.isEmpty, let isfNow = isf(at: now) {
                let hour = rules.calendar.component(.hour, from: now)
                let stepsBefore10 = hour >= 10 ? AOSignalRules.steps(in: context.steps, before: dayStart.addingTimeInterval(10 * 3600), window: 10 * 3600) : nil
                let pQuiet = dayModel.sedentaryProbability(now: now, rodeToday: false, stepsBefore10: stepsBefore10)
                let factor = dayModel.sedentaryFactor(isf: isfNow)
                if pQuiet >= 0.5 { dayForecast = dayForecast ?? "Probably a quiet day (\(Int((pQuiet * 100).rounded()))%)" }
                let movingNow = active.contains(.recentMovement) || active.contains(.exerciseEarly) || active.contains(.exerciseLate)
                if (9..<20).contains(hour), !movingNow, factor > 1.0 {
                    extras.append((reason: "Quiet day", factor: 1 + (factor - 1) * pQuiet))
                }
            }
            if config.stackingGuard && !orefActive {
                let hour = rules.calendar.component(.hour, from: now)
                if AOStackingGuard().active(iob: AOInsulinModel.onBoard(doses, at: now), typicalIOB: typicalIOB[hour],
                                            glucose: glucose.filter { $0.date >= now.addingTimeInterval(-20 * 60) }) {
                    extras.append((reason: "High insulin on board", factor: 0.9))
                    raiseTarget(140)
                }
            }

            // Food bought recently: a little more insulin and a lower target, unless something argues against it.
            await FoodPurchases.shared.recordOutcomes(glucose: glucose, now: now)
            var foodPurchase: (reason: String, factor: Double, targetDrop: Double)?
            if config.enabled, !healthStale, let food = await FoodPurchases.shared.active(at: now) {
                let covered = await isCovered(food.purchase, doses: doses, now: now)
                let hour = rules.calendar.component(.hour, from: now)
                let blocked = FoodPurchaseRules.blocked(FoodPurchaseRules.Conditions(
                    now: now,
                    glucose: glucose,
                    siteFailureSuspected: siteFailure,
                    needsLessInsulin: prep || targetFloor != nil || activeAll[.exerciseEarly] != nil || activeAll[.alcohol] != nil,
                    highInsulinOnBoard: AOStackingGuard().active(iob: AOInsulinModel.onBoard(doses, at: now), typicalIOB: typicalIOB[hour],
                                                                 glucose: glucose.filter { $0.date >= now.addingTimeInterval(-20 * 60) }),
                    alreadyCovered: covered))
                if let blocked {
                    log.default("Food purchase: no increase, %{public}@", blocked)
                } else {
                    foodPurchase = (reason: "Food purchase (\(food.purchase.size.displayName))", factor: food.plan.scale, targetDrop: food.plan.targetDrop)
                }
            }

            // Automatic-bolus damping around activity (read by LoopDataManager for both algorithms).
            if generation != myGeneration {
                // A newer update has taken over and keeps this up to date.
            } else if config.enabled && config.dampAutomaticBolusesAroundActivity {
                let g = AOActivityGuard.factor(now: now, workouts: context.workouts, prepActive: prep,
                                               postFactor: config.postActivityBolusFactor, postWindow: config.postActivityWindow)
                AOActivityGuard.shared.set(factor: g.0, reason: g.1, at: now)
            } else {
                AOActivityGuard.shared.set(factor: 1, reason: nil, at: now)
            }

            // With OpenAPS dosing: activity only (signals above), no recent-sensitivity estimate.
            var dosingConfig = config
            if orefActive { dosingConfig.useAutosens = false }

            // Claude: its percentage replaces the learned patterns; the reductions that protect
            // against lows (before/after rides, moving around, alcohol, stacking guard) stay.
            var decisionSignals = active
            var claudeLine: String?
            var bigIncreaseBlocked: String?
            // Time spent under 50%, counted from the percentage in force until now.
            var deepReduction = load(.deepReduction, as: AODeepReduction.self) ?? AODeepReduction()
            deepReduction.record(scale: ownActive?.settings.insulinNeedsScaleFactor, at: now)
            save(deepReduction as AODeepReduction?, .deepReduction)
            let deepReductionMinutes = deepReduction.minutes(at: now)
            // A plan you confirmed in the Claude chat takes the place of Claude's answer (and of the
            // learned patterns) for its time window, through exactly the same path and guards.
            let plan = AOAssistantPlan.active(AOAssistantStore.plans, at: now)
            if config.enabled && (config.useClaude || plan != nil) {
                bigIncreaseBlocked = AOClaude.bigIncreaseBlocked(
                    latestGlucose: glucose.filter { $0.date <= now }.max { $0.date < $1.date }?.mgdl,
                    iob: AOInsulinModel.onBoard(doses, at: now), typicalIOB: typicalIOB[rules.calendar.component(.hour, from: now)])
                let rideExtras = AOClaude.keptExtras(extras)
                let keptSignals = AOClaude.keptSignals(active, factors: learnedFactors)
                var others: [String] = keptSignals.sorted().map { "\($0.displayName) \(AODecisionEngine.percent(learnedFactors.factor(for: $0)))" }
                others += rideExtras.map { "\($0.reason) \(AODecisionEngine.percent($0.factor))" }
                let bolusGuard = AOActivityGuard.shared.automaticBolusFactor(at: now)
                if let why = bolusGuard.reason { others.append("automatic boluses \(AODecisionEngine.percent(bolusGuard.factor)) (\(why))") }
                if let foodPurchase { others.append("\(foodPurchase.reason) \(AODecisionEngine.percent(foodPurchase.factor))") }
                // Not asked when there's no way to tell what he's been doing.
                var answer: AOClaude.Answer?
                if let plan {
                    let range = AOClaude.range(config)
                    answer = AOClaude.Answer(scale: min(max(plan.scale, range.lowerBound), range.upperBound), reason: plan.reason,
                                             model: "plan", askedAt: now, glucoseDate: now)
                } else if !healthStale {
                    step = "asking Claude"
                    answer = await claudeAnswer(now: now, glucose: glucose, doses: doses, context: context, detected: Set(activeAll.keys).union(active),
                                                otherAdjustments: others, dayForecast: dayForecast, siteFailure: siteFailure,
                                                currentScale: ownActive?.settings.insulinNeedsScaleFactor ?? 1.0,
                                                deepReductionMinutes: deepReductionMinutes, config: config)
                }
                decisionSignals = keptSignals
                extras = rideExtras
                dosingConfig.useAutosens = false
                if let answer, let plan {
                    extras.append((reason: plan.reason.isEmpty ? "Your plan" : "Your plan (\(plan.reason))", factor: answer.scale))
                    let until = DateFormatter.localizedString(from: plan.end, dateStyle: .none, timeStyle: .short)
                    claudeLine = "Your plan until \(until): \(AODecisionEngine.percent(answer.scale))" + (plan.reason.isEmpty ? "" : " — \(plan.reason)")
                } else if let answer {
                    extras.append((reason: "Claude: \(answer.reason)", factor: answer.scale))
                    claudeLine = "Claude (\(AOClaude.models.first { $0.id == answer.model }?.name ?? answer.model)) at \(DateFormatter.localizedString(from: answer.askedAt, dateStyle: .none, timeStyle: .short)): \(AODecisionEngine.percent(answer.scale)) — \(answer.reason) (until \(DateFormatter.localizedString(from: answer.askedAt.addingTimeInterval(AOClaudePacer.hold(answer)), dateStyle: .none, timeStyle: .short)), unless something changes)"
                } else {
                    let why = healthStale ? "No activity data while the phone is locked, so Claude wasn't asked." : load(.claudeError, as: String.self) ?? "No answer yet"
                    claudeLine = why + (why.hasPrefix("Steady") ? " Insulin needs are at your normal settings." : " Loop is easing back to your normal settings.")
                }
            }

            var loweredTarget: ClosedRange<Double>?
            if let foodPurchase {
                // Where other patterns call for clearly less insulin, the target stays as it is.
                let others = decisionSignals.reduce(1.0) { $0 * learnedFactors.factor(for: $1) } * extras.reduce(1.0) { $0 * $1.factor }
                var reason = foodPurchase.reason
                if others >= 0.9, foodPurchase.targetDrop > 0, let scheduled = scheduledTarget(at: now),
                   let lowered = FoodPurchaseRules.loweredTarget(scheduled, drop: foodPurchase.targetDrop) {
                    loweredTarget = lowered
                    reason += ", target lowered to \(Int(lowered.lowerBound))"
                }
                extras.append((reason: reason, factor: foodPurchase.factor))
            }

            // Asleep, usually: increases still work, but the total stays at 120% or less.
            bigIncreaseBlocked = bigIncreaseBlocked ?? AOHealthFreshness.bigIncreaseBlocked(readAt: live.healthReadAt, now: now)

            let decision = AODecisionEngine(config: dosingConfig).decide(AODecisionInput(
                now: now,
                activeSignals: decisionSignals,
                factors: learnedFactors,
                autosens: autosens.factor,
                recentGlucose: glucose.filter { $0.date >= now.addingTimeInterval(-30 * 60) },
                siteFailureSuspected: siteFailure,
                healthDataStale: healthStale,
                currentOwnScale: ownActive?.settings.insulinNeedsScaleFactor,
                otherOverrideActive: current != nil && ownActive == nil,
                extraFactors: extras,
                targetFloor: targetFloor,
                deepReductionMinutes: deepReductionMinutes,
                bigIncreaseBlocked: bigIncreaseBlocked))
            desiredTargetFloor = targetFloor
            desiredLoweredTarget = targetFloor == nil ? loweredTarget : nil

            log.default("Signals %{public}@ autosens %{public}@ -> %{public}@",
                        String(describing: active.map(\.id).sorted()), String(describing: autosens), String(describing: decision))

            // A newer update took over while this one was slow: it must not apply anything.
            guard generation == myGeneration else {
                log.error("Update finished after a newer one started; nothing applied")
                return true
            }
            step = "applying the adjustment"
            let applied = await act(on: decision, mode: config.mode, ownActive: ownActive, now: now)

            // At or below 25% of normal insulin needs, also stop automatic boluses: the closest
            // Loop gets to no automatic insulin. Manual boluses and the pump itself are untouched.
            if config.enabled, config.mode == .automatic, let applied, AOClaude.pausesAutomaticInsulin(applied) {
                AOActivityGuard.shared.set(factor: 0, reason: "Insulin at \(AODecisionEngine.percent(applied))", at: now)
            }
            if config.enabled {
                recordTick(now: now, scale: applied ?? 1.0, signals: decisionSignals)
                if siteFailure { await alertSiteFailure(now: now) }
                if config.preBolusReminders { await remindPreBolusIfDue(now: now, glucose: glucose, doses: doses) }
            }

            status = AOStatus(updatedAt: now, activeSignals: active.sorted(), autosens: autosens.factor,
                              autosensHours: autosens.hours, appliedScale: applied,
                              lastDecision: (!orefActive ? "" : config.learnedPatternsInOpenAPS && config.useTimeOfDayProfile ? "OpenAPS mode — activity and time-of-day adjustments. " : "OpenAPS mode — activity adjustments only. ") + Self.describe(decision, mode: config.mode),
                              siteFailureSuspected: siteFailure,
                              dayForecast: dayForecast,
                              claude: claudeLine)
        } catch {
            log.error("Adaptive override update failed while %{public}@: %{public}@", step, String(describing: error))
            guard generation == myGeneration else { return true }
            let why = "Couldn't finish the update while \(step): \(Self.describeError(error))."
            var s = status
            s.updatedAt = now
            s.lastDecision = why
            if config.enabled && config.useClaude {
                s.claude = why + " Claude wasn't asked; Loop is easing back to your normal settings."
            }
            status = s
        }
        return true
    }

    /// A short, readable reason for a failure.
    static func describeError(_ error: Error) -> String {
        if isHealthLocked(error) { return "Apple Health is locked" }
        if error is AOTimeLimit.TimedOut { return "it took too long" }
        return error.localizedDescription
    }

    /// Returns the scale our override is at after acting (nil if none).
    private func act(on decision: AODecision, mode: AOConfig.Mode, ownActive: TemporaryScheduleOverride?, now: Date) async -> Double? {
        switch decision {
        case .apply(let scale, let reasons):
            if mode == .suggest {
                await suggest(scale: scale, reasons: reasons)
                return ownActive?.settings.insulinNeedsScaleFactor
            }
            let id = UUID()
            let override = TemporaryScheduleOverride(
                context: .custom,
                settings: Self.overrideSettings(scale: scale, target: desiredTarget),
                startDate: now,
                duration: .finite(overrideLifetime),
                enactTrigger: .local,
                syncIdentifier: id)
            ownSyncIdentifier = id
            await loopManager.enactOverride(override)
            let previous = ownActive?.settings.insulinNeedsScaleFactor ?? 1.0
            // Notify on meaningful changes only, not every 5% ramp step.
            if abs(scale - previous) >= 0.1 || ownActive == nil || !hasDesiredTarget(ownActive) {
                let title = abs(scale - 1.0) < 0.005 && desiredTargetFloor != nil
                    ? "Target raised to \(Int(desiredTargetFloor!))"
                    : "Insulin adjusted to \(AODecisionEngine.percent(scale))"
                await notify(id: "AdaptiveOverride", title: title,
                             body: reasons.joined(separator: "\n"))
            }
            return scale

        case .clear(let reason):
            defaults.removeObject(forKey: Key.lastSuggestedScale.full)
            guard ownActive != nil, loopManager.settings.scheduleOverride?.syncIdentifier == ownSyncIdentifier else { return nil }
            await loopManager.enactOverride(nil)
            ownSyncIdentifier = nil
            await notify(id: "AdaptiveOverride", title: "Insulin back to 100%", body: reason)
            return nil

        case .noChange:
            guard var own = ownActive else { return nil }
            if mode == .automatic, !hasDesiredTarget(own) {
                // Same scale, different target (e.g. post-exercise window ended): update in place.
                own.settings = Self.overrideSettings(scale: own.settings.insulinNeedsScaleFactor ?? 1.0, target: desiredTarget)
                own.scheduledEndDate = now.addingTimeInterval(overrideLifetime)
                await loopManager.enactOverride(own)
            } else if mode == .automatic, own.scheduledEndDate.timeIntervalSince(now) < refreshWhenRemaining {
                own.scheduledEndDate = now.addingTimeInterval(overrideLifetime)
                await loopManager.enactOverride(own)
            }
            return own.settings.insulinNeedsScaleFactor
        }
    }

    /// The target our override should have: raised (e.g. after exercise), lowered (after a food purchase), or nil for your normal one.
    private var desiredTarget: ClosedRange<Double>? {
        desiredTargetFloor.map { $0...($0 + 10) } ?? desiredLoweredTarget
    }

    private func hasDesiredTarget(_ override: TemporaryScheduleOverride?) -> Bool {
        let range = override?.settings.targetRange
        guard let range, let desired = desiredTarget else { return range == nil && desiredTarget == nil }
        return abs(range.lowerBound.doubleValue(for: .milligramsPerDeciliter) - desired.lowerBound) < 0.5
            && abs(range.upperBound.doubleValue(for: .milligramsPerDeciliter) - desired.upperBound) < 0.5
    }

    private func scheduledTarget(at date: Date) -> ClosedRange<Double>? {
        guard let range = loopManager.settings.glucoseTargetRangeSchedule?.quantityRange(at: date) else { return nil }
        let low = range.lowerBound.doubleValue(for: .milligramsPerDeciliter)
        let high = range.upperBound.doubleValue(for: .milligramsPerDeciliter)
        return min(low, high)...max(low, high)
    }

    /// Carbs or a manual bolus already entered for this purchase. Unreadable carbs count as covered.
    private func isCovered(_ purchase: FoodPurchase, doses: [AOInsulinDose], now: Date) async -> Bool {
        guard let carbStore,
              let carbs = try? await carbStore.getCarbEntries(start: purchase.date.addingTimeInterval(-FoodPurchaseRules.coveredWindow),
                                                              end: now.addingTimeInterval(3600)) else { return true }
        return FoodPurchaseRules.isCovered(purchase, carbDates: carbs.map(\.startDate),
                                           bolusDates: doses.filter { $0.isBolus && $0.isManual }.map(\.start))
    }

    private static func overrideSettings(scale: Double, target: ClosedRange<Double>?) -> TemporaryScheduleOverrideSettings {
        let range = target.map {
            HKQuantity(unit: .milligramsPerDeciliter, doubleValue: $0.lowerBound)...HKQuantity(unit: .milligramsPerDeciliter, doubleValue: $0.upperBound)
        }
        return TemporaryScheduleOverrideSettings(targetRange: range, insulinNeedsScaleFactor: scale)
    }

    private static func describe(_ d: AODecision, mode: AOConfig.Mode) -> String {
        switch d {
        case .apply(let s, let r):
            return (mode == .suggest ? "Suggesting " : "Applied ") + AODecisionEngine.percent(s) + (r.isEmpty ? "" : " — " + r.joined(separator: "; "))
        case .clear(let r): return "Normal settings — \(r)"
        case .noChange(let r): return r
        }
    }

    private func recordTick(now: Date, scale: Double, signals: Set<AOSignal>) {
        let hour = rules.calendar.dateInterval(of: .hour, for: now)?.start ?? now
        var all = ticks.filter { $0.hourStart > now.addingTimeInterval(-60 * 24 * 3600) }
        if let i = all.lastIndex(where: { $0.hourStart == hour }) {
            all[i].scaleSum += scale; all[i].count += 1; all[i].signals.formUnion(signals.map(\.id))
        } else {
            all.append(AOTickRecord(hourStart: hour, scaleSum: scale, count: 1, signals: Set(signals.map(\.id))))
        }
        save(all, .ticks)
    }

    // MARK: - Alerts and reminders

    private func alertSiteFailure(now: Date) async {
        var alerts = siteAlerts.filter { $0 > now.addingTimeInterval(-30 * 24 * 3600) }
        if let last = alerts.last, now.timeIntervalSince(last) < siteAlertCooldown { return }
        alerts.append(now)
        save(alerts, .siteAlerts)
        await notify(id: "AdaptiveOverride.site", title: "Check your infusion site",
                     body: "Glucose has stayed high for 2 hours despite extra insulin and no meal. Check for a kinked cannula, leak or bubble, and consider changing the site. Extra insulin from adaptive adjustments is paused meanwhile.")
    }

    private func remindPreBolusIfDue(now: Date, glucose: [AOGlucosePoint], doses: [AOInsulinDose]) async {
        guard let habit = AOHabitLearner(calendar: rules.calendar).dueReminder(habits: mealHabits, now: now) else { return }
        let dayKey = ISO8601DateFormatter.string(from: rules.calendar.startOfDay(for: now), timeZone: .current, formatOptions: [.withFullDate])
        let key = "\(dayKey)-\(habit.minuteOfDay)"
        var reminded = (load(.remindedHabits, as: [String].self) ?? []).suffix(50).map { $0 }
        guard !reminded.contains(key) else { return }
        // Skip if you've just bolused, or are already low-ish.
        if doses.contains(where: { $0.isManual && $0.isBolus && $0.start > now.addingTimeInterval(-60 * 60) }) { return }
        if let latest = glucose.max(by: { $0.date < $1.date }), latest.mgdl < 90 { return }
        reminded.append(key)
        save(reminded, .remindedHabits)
        await notify(id: "AdaptiveOverride.prebolus", title: "Meal around \(habit.timeString)?",
                     body: "You usually eat about now (\(Int((habit.frequency * 100).rounded()))% of days). Pre-bolusing 10–20 minutes ahead helps with the spike. A rough carb estimate is fine.")
    }

    private func suggest(scale: Double, reasons: [String]) async {
        let last = defaults.object(forKey: Key.lastSuggestedScale.full) as? Double
        guard last.map({ abs($0 - scale) >= 0.05 }) ?? true else { return }
        defaults.set(scale, forKey: Key.lastSuggestedScale.full)
        await notify(id: "AdaptiveOverride", title: "Suggested override: \(AODecisionEngine.percent(scale))",
                     body: reasons.joined(separator: "\n"))
    }

    private func notify(id: String, title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: - Claude

    /// Claude's current answer: asked when `AOClaudePacer` finds a reason to, kept for as long as it
    /// stands. nil (100%) when all is steady, there's no key, or Claude couldn't be reached.
    private func claudeAnswer(now: Date, glucose: [AOGlucosePoint], doses: [AOInsulinDose], context: AOContext,
                              detected: Set<AOSignal>, otherAdjustments: [String], dayForecast: String?,
                              siteFailure: Bool, currentScale: Double, deepReductionMinutes: Double, config: AOConfig) async -> AOClaude.Answer? {
        let newest = glucose.filter { $0.date <= now }.max { $0.date < $1.date }
        guard let key = AOClaudeKeychain.apiKey, !key.isEmpty else {
            save("No Anthropic API key yet: add one in Adaptive Adjustments settings.", .claudeError)
            return nil
        }
        guard let latest = newest, now.timeIntervalSince(latest.date) <= config.glucoseStaleAfter else {
            save("No recent CGM reading, so Claude wasn't asked.", .claudeError)
            return nil
        }

        let hour = rules.calendar.component(.hour, from: now)
        let onBoard = AOInsulinModel.onBoard(doses.filter { $0.start <= now }, at: now)
        let forecast = await loopForecast(now: now)
        let outing = await AOOutlookCenter.shared.outingForDecisions(now: now)

        // Is there anything to ask? (On the phone, see AOClaudePacer.)
        var pace = load(.claudePace, as: AOClaudePacer.State.self) ?? AOClaudePacer.State()
        let cached = load(.claudeAnswer, as: AOClaude.Answer.self).flatMap { $0.model == config.claudeModel ? $0 : nil }
        guard let moment = AOClaudeMoment(
            now: now, glucose: glucose, forecast: forecast, insulinOnBoard: onBoard, typicalInsulinOnBoard: typicalIOB[hour],
            lastManualBolus: doses.filter { $0.isBolus && $0.isManual && $0.start <= now }.map(\.start).max(), signals: Set(detected.map(\.displayName) + [outing?.signal].compactMap { $0 }),
            siteProblem: siteFailure, stepsLastHour: context.steps.isEmpty ? nil : AOSignalRules.steps(in: context.steps, before: now, window: 3600),
            calendar: rules.calendar) else { return nil }
        let step: AOClaudePacer.Step = askClaudeAnyway ? .ask("you asked") : AOClaudePacer.step(moment, answer: cached, state: pace)
        askClaudeAnyway = false
        var why = ""
        switch step {
        case .hold: return cached
        case .steady:
            save(nil as AOClaude.Answer?, .claudeAnswer)
            save("Steady, so Claude isn't needed" + (pace.lastAsk.map { " (last asked \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .short)))" } ?? "") + ".", .claudeError)
            return nil
        case .wait:
            save(nil as AOClaude.Answer?, .claudeAnswer)
            if pace.failures == 0 { save("Claude was asked a moment ago.", .claudeError) }
            return nil
        case .ask(let reason): why = reason
        }
        log.default("Asking Claude: %{public}@", why)
        pace.lastAsk = now
        pace.moment = moment
        pace.failures += 1   // until it answers
        save(pace as AOClaudePacer.State?, .claudePace)
        // If it can't be reached, the last answer stands a little past its time.
        let fallback = cached.flatMap { now.timeIntervalSince($0.askedAt) < AOClaudePacer.hold($0) + AOClaudePacer.grace ? $0 : nil }
        let settings = loopManager.settings
        var target: ClosedRange<Double>?
        if let range = settings.glucoseTargetRangeSchedule?.quantityRange(at: now) {
            let low = range.lowerBound.doubleValue(for: .milligramsPerDeciliter)
            let high = range.upperBound.doubleValue(for: .milligramsPerDeciliter)
            target = min(low, high)...max(low, high)
        }
        var lastNight: String?
        if let night = rules.lastNight(before: now, context: context) {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "HH:mm"; f.calendar = rules.calendar; f.timeZone = rules.calendar.timeZone
            lastNight = "in bed about \(f.string(from: night.bedtime)), up about \(f.string(from: night.wake))"
            if let usual = context.usualBedtime {
                let late = (rules.bedtimeOffset(night.bedtime, wake: night.wake) - usual) / 60
                if abs(late) >= 30 { lastNight! += late > 0 ? " (\(Int(late)) min later than usual)" : " (\(Int(-late)) min earlier than usual)" }
            }
        }
        let carbs = (try? await historyCarbs(start: now.addingTimeInterval(-6 * 3600), end: now)) ?? []
        let snapshot = AOClaude.Snapshot(
            now: now, glucose: glucose, doses: doses, carbs: carbs, insulinOnBoard: onBoard,
            typicalInsulinOnBoard: typicalIOB[hour], isf: isf(at: now), basal: basal(at: now), target: target,
            range: AOClaude.range(config), currentScale: currentScale,
            activeSignals: detected.sorted().map(\.displayName), otherAdjustments: otherAdjustments,
            dayForecast: dayForecast,
            siteAgeHours: context.siteChanges.last(where: { $0.date <= now }).map { now.timeIntervalSince($0.date) / 3600 },
            siteFailureSuspected: siteFailure, deepReductionMinutes: deepReductionMinutes,
            stepsLast2h: context.steps.isEmpty ? nil : AOSignalRules.steps(in: context.steps, before: now),
            lastNight: lastNight, forecast: forecast,
            notes: decisionNotes(now: now) + [outing?.note].compactMap { $0 },
            calendar: rules.calendar)

        let reply = await askClaude(model: config.claudeModel, prompt: AOClaude.userPrompt(snapshot) + "\nAsked now because: \(why).",
                                    instructions: config.claudeInstructions, key: key)
        guard let text = reply.text else {
            save("Claude didn't answer (\(reply.error ?? "unknown error")).", .claudeError)
            log.error("Claude: %{public}@", reply.error ?? "no reply")
            return fallback
        }
        guard let parsed = AOClaude.parse(text, range: AOClaude.range(config)) else {
            save("Claude's answer couldn't be used.", .claudeError)
            log.error("Claude reply not usable: %{public}@", String(text.prefix(300)))
            return fallback
        }
        let fresh = AOClaude.Answer(scale: parsed.scale, reason: parsed.reason, model: config.claudeModel, askedAt: now, glucoseDate: latest.date, hold: parsed.hold)
        pace.failures = 0
        save(pace as AOClaudePacer.State?, .claudePace)
        AOAssistantStore.recordDecision(AOClaudeDecision(date: now, scale: parsed.scale, reason: parsed.reason, glucose: latest.mgdl, model: config.claudeModel))
        save(fresh as AOClaude.Answer?, .claudeAnswer)
        save(nil as String?, .claudeError)
        return fresh
    }

    /// Loop's latest predicted glucose, in mg/dL, if it starts near now (nothing otherwise).
    private func loopForecast(now: Date) async -> [AOGlucosePoint] {
        let predicted: [AOGlucosePoint] = await withCheckedContinuation { continuation in
            loopManager.getLoopState { _, state in
                let points = (state.predictedGlucose ?? []).map {
                    AOGlucosePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: .milligramsPerDeciliter))
                }
                continuation.resume(returning: points)
            }
        }
        guard let first = predicted.first, abs(first.date.timeIntervalSince(now)) <= 15 * 60 else { return [] }
        return predicted
    }

    private func askClaude(model: String, prompt: String, instructions: String?, key: String) async -> (text: String?, error: String?) {
        guard let body = AOClaude.requestBody(model: model, user: prompt, instructions: instructions),
              let url = URL(string: "https://api.anthropic.com/v1/messages") else { return (nil, "couldn't build the request") }
        var request = URLRequest(url: url, timeoutInterval: 40)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let reply = AOClaude.replyText(data)
            AOTokenBook.record(data, model: model, purpose: .decisions, hourCache: true)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return (nil, reply.error ?? "HTTP \(http.statusCode)")
            }
            return reply
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    /// Asks Claude right away (settings screen "Test" button); returns what the status shows.
    func testClaude() async -> String {
        askClaudeAnyway = true
        guard await update() else {
            return "An update is already running. Try again in a minute."
        }
        if let line = status.claude { return line }
        let c = config
        if !c.enabled { return "Adaptive adjustments are off." }
        if !c.useClaude { return "Claude is off." }
        return "Claude wasn't asked, and no reason was recorded."
    }

    // MARK: - Learning (daily) and weekly analysis

    func relearn(now: Date = Date(), forceWeekly: Bool = false) async throws {
        let start = now.addingTimeInterval(-learningLookback)
        // Loop's own store has only 7 days; history() fills in the rest from Apple Health.
        async let glucoseTask = historyGlucose(start: start, end: now)
        async let dosesTask = historyDoses(start: start.addingTimeInterval(-4 * 3600), end: now)
        async let contextTask = fetchContext(start: start.addingTimeInterval(-rules.exerciseLateWindow), end: now, now: now, physiologyDays: 62)
        let (glucose, doses, baseContext) = try await (glucoseTask, dosesTask, contextTask)
        var context = baseContext
        context.meals = AOMealDetector().meals(glucose: glucose, doses: doses)
        let usualBedtime = rules.usualBedtime(context: context, before: now)
        context.usualBedtime = usualBedtime
        save(usualBedtime, .usualBedtime)
        let buckets = AOBucketBuilder(rules: rules).build(glucose: glucose, doses: doses, context: context, start: start, end: now)

        if let isfNow = isf(at: now) {
            var learner = AOPatternLearner()
            learner.shrinkagePrior = config.learningStrength.patternShrinkage
            learner.minEpisodes = config.learningStrength.patternMinEpisodes
            learnedFactors = learner.learn(buckets: buckets, isfMgdlPerUnit: isfNow, learnedAt: now)
        }
        save(AOHabitLearner(calendar: rules.calendar).habits(meals: context.meals, start: start, end: now), .habits)
        save(AOWorkoutHabitLearner(calendar: rules.calendar).habits(workouts: context.workouts,
                                                                    start: now.addingTimeInterval(-28 * 24 * 3600), end: now), .workoutHabits)
        var profile = timeOfDayProfile
        if profile.isDue(now: now) { profile.update(glucose: glucose, now: now, calendar: rules.calendar) }
        save(profile, .todProfile)
        // Typical insulin on board by hour (last 14 days), for the stacking guard.
        var iobByHour: [Int: [Double]] = [:]
        var sampleTime = now.addingTimeInterval(-14 * 24 * 3600)
        while sampleTime < now {
            iobByHour[rules.calendar.component(.hour, from: sampleTime), default: []].append(AOInsulinModel.onBoard(
                doses.filter { $0.start > sampleTime.addingTimeInterval(-7 * 3600) && $0.start <= sampleTime }, at: sampleTime))
            sampleTime = sampleTime.addingTimeInterval(20 * 60)
        }
        let typical = iobByHour.compactMapValues { $0.median }
        save(typical, .typicalIOB)

        // Stuck high: learned from what happened after past episodes (see AOStuckHighDetector).
        if isf(at: now) != nil {
            let stuck = AOStuckHighDetector()
            let calendar = rules.calendar
            let episodes = stuck.episodes(glucose: glucose, doses: doses) { stuck.requiredIOB(typical: typical[calendar.component(.hour, from: $0)]) }
            var estimates: [Double] = []
            var nearMeal = 0
            var judged = 0
            for episode in episodes {
                switch stuck.outcome(of: episode, glucose: glucose, meals: context.meals) {
                case .estimate(let e): estimates.append(e); judged += 1
                case .nearMeal: nearMeal += 1; judged += 1
                case .tooSoon: break
                }
            }
            var learner = AOPatternLearner()
            learner.shrinkagePrior = config.learningStrength.patternShrinkage
            learner.minEpisodes = config.learningStrength.patternMinEpisodes
            var f = learnedFactors
            let id = AOSignal.stuckHigh.id
            f.factors[id] = learner.learnFromOutcomes(estimates)
            f.episodes[id] = estimates.count
            f.seen = (f.seen ?? [:]).merging([id: judged]) { $1 }
            if nearMeal > 0 {
                f.skipped = (f.skipped ?? [:]).merging([id: [AOEpisodeSkip.nearMealOrBolus.rawValue: nearMeal]]) { $1 }
            }
            learnedFactors = f
        }

        // Day summaries for the last 60 days (needs its own, longer fetch of workouts and steps).
        let dayStart = now.addingTimeInterval(-60 * 24 * 3600)
        async let longWorkouts = fetchWorkouts(start: dayStart, end: now)
        async let longSteps = fetchHourlySteps(start: dayStart, end: now)
        async let longGlucose = historyGlucose(start: dayStart, end: now)
        async let longDoses = historyDoses(start: dayStart, end: now)
        let (lw, ls, lgPoints, ldDoses) = try await (longWorkouts, longSteps, longGlucose, longDoses)
        var summaries: [AODaySummary] = []
        var day = rules.calendar.startOfDay(for: dayStart)
        let today = rules.calendar.startOfDay(for: now)
        while day < today {
            summaries.append(AODayModel.summarize(day: day, workouts: lw, hourlySteps: ls, glucose: lgPoints, doses: ldDoses, calendar: rules.calendar))
            day = rules.calendar.date(byAdding: .day, value: 1, to: day)!
        }
        save(summaries, .daySummaries)

        // Effectiveness: snapshot "before" once, then judge "after" against it.
        var notes = effectivenessNotes
        if let enabledAt {
            var snapshot = load(.snapshot, as: AOBaselineSnapshot.self)
            if snapshot == nil {
                let before = buckets.filter { $0.start < enabledAt }
                if before.count >= 118 {   // ~7 days of usable hours
                    snapshot = AOEffectivenessEvaluator.snapshot(buckets: before, takenAt: now)
                    save(snapshot, .snapshot)
                }
            }
            if let snapshot {
                let result = AOEffectivenessEvaluator().evaluate(snapshot: snapshot,
                                                                 bucketsSinceEnabled: buckets.filter { $0.start >= enabledAt },
                                                                 ticks: ticks, now: now)
                if !result.signalsToDisable.isEmpty || result.demoteToSuggest {
                    var c = config
                    c.disabledSignals.formUnion(result.signalsToDisable)
                    if result.demoteToSuggest { c.mode = .suggest }
                    save(c, .config)
                    notes.append(contentsOf: result.messages)
                    save(Array(notes.suffix(20)), .effectivenessNotes)
                    await notify(id: "AdaptiveOverride.effectiveness", title: "Adaptive adjustments changed themselves",
                                 body: result.messages.joined(separator: "\n"))
                }
            }
        }

        // Weekly: settings suggestions (the weekly report runs on its own schedule, see generateScheduledReportIfDue).
        let lastWeekly = load(.lastWeeklyAt, as: Date.self) ?? .distantPast
        if forceWeekly || now.timeIntervalSince(lastWeekly) >= weeklyInterval {
            let tuner = AOSettingsTuner()
            let isfFn: (Date) -> Double? = { [weak self] in self?.isf(at: $0) }
            let basalFn: (Date) -> Double? = { [weak self] in self?.basal(at: $0) }
            let recent = buckets.filter { $0.start >= now.addingTimeInterval(-28 * 24 * 3600) }
            let s = AOSettingsSuggestions(basal: tuner.suggestBasal(buckets: recent, isf: isfFn, basal: basalFn),
                                          isf: tuner.suggestISF(glucose: glucose, doses: doses, meals: context.meals,
                                                                isf: isfFn, basal: basalFn, now: now),
                                          generatedAt: now)
            save(s, .suggestions)
            save(now, .lastWeeklyAt)
        }
        log.default("Relearned: factors %{public}@", String(describing: learnedFactors.factors))
    }

    // MARK: - Data fetching

    private static func point(_ s: StoredGlucoseSample) -> AOGlucosePoint {
        AOGlucosePoint(date: s.startDate, mgdl: s.quantity.doubleValue(for: .milligramsPerDeciliter))
    }

    private static func dose(_ d: DoseEntry) -> AOInsulinDose {
        AOInsulinDose(start: d.startDate, end: d.endDate, units: d.deliveredUnits ?? d.programmedUnits,
                      isBolus: d.type == .bolus, isManual: d.type == .bolus && d.automatic != true)
    }

    /// What the signals need from Apple Health, and when it was read.
    private struct HealthReadings {
        var readAt: Date?
        var workouts: [AOWorkout] = []
        var sleep: [AOSleepInterval] = []
        var physiology: (hrv: [AOMetricSample], rhr: [AOMetricSample], temp: [AOMetricSample]) = ([], [], [])
        var steps: [AOMetricSample] = []
    }

    /// Apple Health can't be read while the phone is locked.
    private static func isHealthLocked(_ error: Error) -> Bool {
        (error as? HKError)?.code == .errorDatabaseInaccessible
    }

    private func readHealth(start: Date, end: Date, now: Date, physiologyDays: Double) async throws -> HealthReadings {
        async let workouts = fetchWorkouts(start: start, end: end)
        async let sleep = fetchSleep(start: start.addingTimeInterval(-24 * 3600), end: end)
        async let physiology = fetchPhysiology(days: physiologyDays, now: now)
        async let steps = fetchHourlySteps(start: max(start, now.addingTimeInterval(-32 * 24 * 3600)), end: end)
        return try await HealthReadings(readAt: now, workouts: workouts, sleep: sleep, physiology: physiology, steps: steps)
    }

    /// Everything read fresh; throws while the phone is locked (learning must not run on partial history).
    private func fetchContext(start: Date, end: Date, now: Date, physiologyDays: Double) async throws -> AOContext {
        let health = try await readHealth(start: start, end: end, now: now, physiologyDays: physiologyDays)
        return await makeContext(health: health, start: start, end: end, now: now)
    }

    /// For the 5-minute update: with the phone locked, uses what was last read from Health, so the
    /// low protections, ride detection and reductions don't stop. Only called from `update`.
    /// Activity for the live update. Never fails: if Apple Health can't be read (locked, slow, or
    /// any other error), the last readings are used, `healthReadAt` stays old, and the usual
    /// stale-data rule applies (no increases unless the motion log can be read).
    private func fetchLiveContext(start: Date, now: Date) async -> (context: AOContext, healthReadAt: Date?) {
        var health: HealthReadings
        let read: Result<HealthReadings, Error> = await AOTimeLimit.run(seconds: 45, fallback: .failure(AOTimeLimit.TimedOut())) { [weak self] () async -> Result<HealthReadings, Error> in
            guard let self else { return .failure(AOTimeLimit.TimedOut()) }
            do { return .success(try await self.readHealth(start: start, end: now, now: now, physiologyDays: 32)) } catch { return .failure(error) }
        }
        switch read {
        case .success(let readings):
            health = readings
            lastHealthReadings = readings
        case .failure(let error):
            if !Self.isHealthLocked(error) { log.error("Apple Health read failed: %{public}@", Self.describeError(error)) }
            health = lastHealthReadings ?? HealthReadings()
            // Steps since then from the phone itself; otherwise hours of walking would look like sleep.
            let since = health.readAt ?? start
            let phoneSteps: [AOMetricSample] = await AOTimeLimit.run(seconds: 20, fallback: []) { [weak self] () async -> [AOMetricSample] in
                guard let self else { return [] }
                return await self.pedometerHourlySteps(from: since, to: now)
            }
            health.steps += phoneSteps
        }
        return (await makeContext(health: health, start: start, end: now, now: now), health.readAt)
    }

    private func makeContext(health: HealthReadings, start: Date, end: Date, now: Date) async -> AOContext {
        // Site changes only feed the site signals: if the pump history can't be read, carry on without them.
        let p: [Date] = await AOTimeLimit.run(seconds: 20, fallback: []) { [weak self] () async -> [Date] in
            guard let self else { return [] }
            do { return try await self.fetchPumpSiteChanges(since: start.addingTimeInterval(-10 * 24 * 3600)) } catch {
                self.log.error("Pump site changes unavailable: %{public}@", String(describing: error))
                return []
            }
        }
        // Motion log covers the last 7 days at most; recent hours are what matter for live detection.
        let motionStart = max(start, now.addingTimeInterval(-13 * 3600))
        let motionSamples: [AOMotionSample] = config.useMotionDetection
            ? await AOTimeLimit.run(seconds: 20, fallback: []) { [motion] () async -> [AOMotionSample] in await motion.samples(from: motionStart, to: end) }
            : []
        let liveSessions = AOMotionWorkoutDetector().sessions(from: motionSamples, now: end)
        var steps = health.steps
        // Live top-up: Health's step totals lag; the pedometer knows the last 2 h now.
        let pedometerLive: Double? = await AOTimeLimit.run(seconds: 20, fallback: nil) { [weak self] () async -> Double? in
            guard let self else { return nil }
            return await self.pedometerSteps(from: end.addingTimeInterval(-2 * 3600), to: end)
        }
        if let live = pedometerLive {
            let inHealth = AOSignalRules.steps(in: steps, before: end)
            if live > inHealth { steps.append(AOMetricSample(date: end.addingTimeInterval(-60), value: live - inHealth)) }
        }
        return AOContext(workouts: AOMotionWorkoutDetector.merge(health: health.workouts, motion: liveSessions), nights: rules.nights(from: health.sleep),
                         siteChanges: mergeSiteChanges(pump: p, manual: manualSiteChanges),
                         hrv: health.physiology.hrv, restingHeartRate: health.physiology.rhr, wristTemperature: health.physiology.temp,
                         logs: logs, steps: steps,
                         // The log always has entries for a 13-hour window, so empty means it couldn't be read.
                         motionReadable: !motionSamples.isEmpty)
    }

    /// Pump-reported changes are the source of truth for timing; a manual log within 3 h
    /// adds its location. Manual logs with no matching pump event count on their own.
    private func mergeSiteChanges(pump: [Date], manual: [AOSiteChange]) -> [AOSiteChange] {
        var result = pump.map { AOSiteChange(date: $0, location: nil) }
        for m in manual {
            if let i = result.firstIndex(where: { abs($0.date.timeIntervalSince(m.date)) < 3 * 3600 }) {
                result[i].location = m.location ?? result[i].location
            } else {
                result.append(m)
            }
        }
        return result.sorted { $0.date < $1.date }
    }

    private func fetchPumpSiteChanges(since: Date) async throws -> [Date] {
        let events: [PersistedPumpEvent] = try await withCheckedThrowingContinuation { continuation in
            doseStore.getPumpEventValues(since: since) { result in
                switch result {
                case .success(let events): continuation.resume(returning: events)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
        var dates: [Date] = []
        for e in events.sorted(by: { $0.date < $1.date }) {
            guard let type = e.type else { continue }
            let isSiteChange: Bool
            switch type {
            case .replaceComponent(componentType: .pump), .replaceComponent(componentType: .infusionSet), .prime:
                isSiteChange = true
            default:
                isSiteChange = false
            }
            // Several events (rewind, prime, fill cannula) belong to one change.
            if isSiteChange, dates.last.map({ e.date.timeIntervalSince($0) > 3 * 3600 }) ?? true {
                dates.append(e.date)
            }
        }
        return dates
    }

    private func fetchPhysiology(days: Double, now: Date) async throws -> (hrv: [AOMetricSample], rhr: [AOMetricSample], temp: [AOMetricSample]) {
        if days <= 32, let cache = physiologyCache, now.timeIntervalSince(cache.fetchedAt) < 3600 {
            return (cache.hrv, cache.rhr, cache.temp)
        }
        let start = now.addingTimeInterval(-days * 24 * 3600)
        async let hrv = fetchQuantity(.heartRateVariabilitySDNN, unit: .secondUnit(with: .milli), start: start, end: now)
        async let rhr = fetchQuantity(.restingHeartRate, unit: HKUnit.count().unitDivided(by: .minute()), start: start, end: now)
        async let temp = fetchQuantity(.appleSleepingWristTemperature, unit: .degreeCelsius(), start: start, end: now)
        let result = try await (hrv, rhr, temp)
        if days <= 32 { physiologyCache = (now, result.0, result.1, result.2) }
        return result
    }

    private func fetchQuantity(_ id: HKQuantityTypeIdentifier, unit: HKUnit, start: Date, end: Date) async throws -> [AOMetricSample] {
        guard let type = HKObjectType.quantityType(forIdentifier: id) else { return [] }
        return try await fetchSamples(type: type, start: start, end: end)
            .compactMap { $0 as? HKQuantitySample }
            .map { AOMetricSample(date: $0.startDate, value: $0.quantity.doubleValue(for: unit)) }
    }

    var daySummaries: [AODaySummary] { load(.daySummaries, as: [AODaySummary].self) ?? [] }

    // MARK: - Context for the home chart's "usually next"

    private struct StoredSession: Codable, Equatable {
        let start: Date
        let end: Date
    }

    /// Insulin, workouts and steps from `start` to `end`, so the home chart can match past
    /// moments on insulin on board and activity. Rides and runs detected from motion are saved,
    /// because the phone's motion log only reaches back 7 days and commutes often aren't in Health.
    func homeOutcomeContext(start: Date, end: Date) async -> HomeOutcomeContext {
        // Insulin acts for 6 h and exercise effects last 12 h, so look back further than `start`.
        let lookback = start.addingTimeInterval(-12 * 3600)
        async let dosesResult = try? historyDoses(start: lookback, end: end)
        async let healthWorkouts = try? fetchWorkouts(start: lookback, end: end)
        async let hourlySteps = try? fetchHourlySteps(start: start.addingTimeInterval(-3 * 3600), end: end)

        var stored = load(.motionSessions, as: [StoredSession].self) ?? []
        let now = Date()
        if config.useMotionDetection, end > now.addingTimeInterval(-7 * 24 * 3600) {
            let from = max(lookback, now.addingTimeInterval(-7 * 24 * 3600))
            let detected = AOMotionWorkoutDetector().sessions(from: await motion.samples(from: from, to: end), now: min(end, now))
            var changed = false
            for d in detected {
                // A session still going grows on each refresh: replace the overlapping one.
                if let i = stored.firstIndex(where: { $0.start < d.end && $0.end > d.start }) {
                    let merged = StoredSession(start: min(stored[i].start, d.start), end: max(stored[i].end, d.end))
                    if merged != stored[i] { stored[i] = merged; changed = true }
                } else {
                    stored.append(StoredSession(start: d.start, end: d.end))
                    changed = true
                }
            }
            if changed {
                let keepFrom = now.addingTimeInterval(-120 * 24 * 3600)
                stored = stored.filter { $0.end > keepFrom }.sorted { $0.start < $1.start }
                save(stored, .motionSessions)
            }
        }
        let motionWorkouts = stored.filter { $0.end > lookback && $0.start < end }.map { AOWorkout(start: $0.start, end: $0.end) }

        var steps = await hourlySteps ?? []
        // Health's step totals lag; for a range ending now, top up the last 2 h from the pedometer.
        if end > now.addingTimeInterval(-10 * 60), let live = await pedometerSteps(from: now.addingTimeInterval(-2 * 3600), to: now) {
            let inHealth = AOSignalRules.steps(in: steps, before: now)
            if live > inHealth { steps.append(AOMetricSample(date: now.addingTimeInterval(-60), value: live - inHealth)) }
        }
        return HomeOutcomeContext(doses: await dosesResult ?? [],
                                  workouts: AOMotionWorkoutDetector.merge(health: await healthWorkouts ?? [], motion: motionWorkouts),
                                  steps: steps)
    }

    /// Hourly step totals from Health (de-duplicated across iPhone and Watch by Health's statistics).
    private func fetchHourlySteps(start: Date, end: Date) async throws -> [AOMetricSample] {
        guard let type = HKObjectType.quantityType(forIdentifier: .stepCount) else { return [] }
        let anchor = rules.calendar.startOfDay(for: start)
        return try await withCheckedThrowingContinuation { continuation in
            let query = HKStatisticsCollectionQuery(quantityType: type,
                                                    quantitySamplePredicate: HKQuery.predicateForSamples(withStart: start, end: end, options: []),
                                                    options: .cumulativeSum, anchorDate: anchor, intervalComponents: DateComponents(hour: 1))
            query.initialResultsHandler = { _, collection, error in
                if let error {
                    let code = (error as? HKError)?.code
                    if code == .errorAuthorizationDenied || code == .errorAuthorizationNotDetermined || code == .errorNoData {
                        continuation.resume(returning: [])
                    } else {
                        continuation.resume(throwing: error)
                    }
                    return
                }
                var out: [AOMetricSample] = []
                collection?.enumerateStatistics(from: start, to: end) { stat, _ in
                    if let q = stat.sumQuantity() {
                        // Stamp mid-hour so "steps before t" counts a whole hour only once it has mostly passed.
                        out.append(AOMetricSample(date: stat.startDate.addingTimeInterval(30 * 60), value: q.doubleValue(for: .count())))
                    }
                }
                continuation.resume(returning: out)
            }
            healthStore.execute(query)
        }
    }

    /// Pedometer steps hour by hour, stamped mid-way like `fetchHourlySteps`. The phone keeps 7 days.
    private func pedometerHourlySteps(from start: Date, to end: Date) async -> [AOMetricSample] {
        var out: [AOMetricSample] = []
        var from = start
        while from < end {
            let hourEnd = rules.calendar.dateInterval(of: .hour, for: from)?.end ?? from.addingTimeInterval(3600)
            let to = min(hourEnd, end)
            if let steps = await pedometerSteps(from: from, to: to), steps > 0 {
                out.append(AOMetricSample(date: from.addingTimeInterval(to.timeIntervalSince(from) / 2), value: steps))
            }
            from = to
        }
        return out
    }

    private func pedometerSteps(from start: Date, to end: Date) async -> Double? {
        guard CMPedometer.isStepCountingAvailable(), CMPedometer.authorizationStatus() == .authorized else { return nil }
        return await withCheckedContinuation { continuation in
            pedometer.queryPedometerData(from: start, to: end) { data, _ in
                continuation.resume(returning: data?.numberOfSteps.doubleValue)
            }
        }
    }

    private func fetchWorkouts(start: Date, end: Date) async throws -> [AOWorkout] {
        try await fetchSamples(type: HKObjectType.workoutType(), start: start, end: end)
            .map { AOWorkout(start: $0.startDate, end: $0.endDate) }
    }

    private func fetchSleep(start: Date, end: Date) async throws -> [AOSleepInterval] {
        let notAsleep: Set<Int> = [HKCategoryValueSleepAnalysis.inBed.rawValue, HKCategoryValueSleepAnalysis.awake.rawValue]
        return try await fetchSamples(type: HKObjectType.categoryType(forIdentifier: .sleepAnalysis)!, start: start, end: end)
            .compactMap { $0 as? HKCategorySample }
            .filter { !notAsleep.contains($0.value) }
            .map { AOSleepInterval(start: $0.startDate, end: $0.endDate) }
    }

    private func fetchSamples(type: HKSampleType, start: Date, end: Date) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { continuation in
            let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: [])
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit, sortDescriptors: nil) { _, samples, error in
                if let error {
                    // No permission or no data means "no signal", not a failed update.
                    let code = (error as? HKError)?.code
                    if code == .errorAuthorizationDenied || code == .errorAuthorizationNotDetermined || code == .errorNoData {
                        continuation.resume(returning: [])
                    } else {
                        continuation.resume(throwing: error)
                    }
                } else {
                    continuation.resume(returning: samples ?? [])
                }
            }
            healthStore.execute(query)
        }
    }
}

// MARK: - Anthropic API key (Keychain)

/// The Anthropic API key, kept in this phone's Keychain (never in settings files or the code).
/// Readable after the first unlock, so Loop can ask Claude while the phone is locked.
enum AOClaudeKeychain {
    private static let service = "com.loopkit.Loop.AdaptiveOverride.Claude"
    private static let account = "anthropic-api-key"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static var apiKey: String? {
        get {
            var q = query
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let value = newValue?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(value.utf8)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    static var hasKey: Bool { !(apiKey ?? "").isEmpty }
}


// MARK: - Time limits

/// Waits for `work` for at most `seconds`, then goes on with `fallback`. Unlike a task group,
/// this doesn't wait for work that never finishes (a system callback that never comes): that
/// work is left running in the background and its result, if it ever arrives, is dropped.
enum AOTimeLimit {
    struct TimedOut: Error, LocalizedError {
        var errorDescription: String? { "it took too long" }
    }

    private final class Once {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    static func run<T>(seconds: TimeInterval, fallback: T, _ work: @escaping () async -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            let once = Once()
            Task {
                let value = await work()
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() { continuation.resume(returning: fallback) }
            }
        }
    }

    /// Throwing version: the work's own error, or `TimedOut`.
    static func run<T>(seconds: TimeInterval, _ work: @escaping () async throws -> T) async throws -> T {
        let result: Result<T, Error> = await run(seconds: seconds, fallback: .failure(TimedOut())) { () async -> Result<T, Error> in
            do { return .success(try await work()) } catch { return .failure(error) }
        }
        return try result.get()
    }
}


// MARK: - Looking ahead (see AOOutlookCenter)

extension AdaptiveOverrideManager {
    func outlookBody(now: Date) async -> AOBodyNow {
        let doses = ((try? await AOTimeLimit.run(seconds: 20) { [doseStore] () async throws -> [DoseEntry] in
            try await doseStore.getDoses(start: now.addingTimeInterval(-8 * 3600), end: now)
        }) ?? []).map(Self.dose)
        let glucose = await outlookGlucose(from: now.addingTimeInterval(-3600), to: now)
        let forecast: [AOGlucosePoint] = await AOTimeLimit.run(seconds: 15, fallback: []) { [weak self] () async -> [AOGlucosePoint] in
            guard let self else { return [] }
            return await self.loopForecast(now: now)
        }
        let current = loopManager.settings.scheduleOverride.flatMap { $0.hasFinished(relativeTo: now) ? nil : $0 }
        let s = status
        var body = AOBodyNow()
        if let latest = glucose.last, now.timeIntervalSince(latest.date) <= 15 * 60 {
            body.glucose = latest.mgdl
            let half = latest.date.addingTimeInterval(-30 * 60)
            body.change30 = glucose.last { $0.date <= half.addingTimeInterval(150) }.map { latest.mgdl - $0.mgdl }
        }
        body.insulinOnBoard = AOInsulinModel.onBoard(doses.filter { $0.start <= now }, at: now)
        body.typicalInsulinOnBoard = outlookTypicalIOB(at: now)
        body.forecast = AOClaude.forecastLine(forecast, now: now, format: AOOutlookPrompt.formatter(rules.calendar, "HH:mm"))
        body.currentPercent = Int(((current?.settings.insulinNeedsScaleFactor ?? 1) * 100).rounded())
        body.dayForecast = s.dayForecast
        body.signals = s.activeSignals.map(\.displayName)
        return body
    }

    private func outlookTypicalIOB(at now: Date) -> Double? { typicalIOB[rules.calendar.component(.hour, from: now)] }

    func outlookGlucose(from start: Date, to end: Date) async -> [AOGlucosePoint] {
        ((try? await AOTimeLimit.run(seconds: 20) { [glucoseStore] () async throws -> [StoredGlucoseSample] in
            try await glucoseStore.getGlucoseSamples(start: start, end: end)
        }) ?? []).map(Self.point).sorted { $0.date < $1.date }
    }

    func outlookActivity(now: Date) async -> AOActivityNow {
        let dayStart = rules.calendar.startOfDay(for: now)
        var activity = AOActivityNow()
        let motionSamples: [AOMotionSample] = await AOTimeLimit.run(seconds: 15, fallback: []) { [motion] () async -> [AOMotionSample] in
            await motion.samples(from: dayStart, to: now)
        }
        let live = AOMotionWorkoutDetector().sessions(from: motionSamples, now: now)
        let health = (lastHealthReadings?.workouts ?? []).filter { $0.start >= dayStart }
        activity.ridesToday = AOMotionWorkoutDetector.merge(health: health, motion: live).map { DateInterval(start: $0.start, end: max($0.end, $0.start)) }
        if let last = live.last, now.timeIntervalSince(last.end) < 5 * 60 {
            activity.moving = motionSamples.last { $0.kind != .other }?.kind == .cycling ? "cycling" : "running"
        }
        let today: Double? = await AOTimeLimit.run(seconds: 15, fallback: nil) { [weak self] () async -> Double? in
            guard let self else { return nil }
            return await self.pedometerSteps(from: dayStart, to: now)
        }
        let hour: Double? = await AOTimeLimit.run(seconds: 15, fallback: nil) { [weak self] () async -> Double? in
            guard let self else { return nil }
            return await self.pedometerSteps(from: now.addingTimeInterval(-3600), to: now)
        }
        activity.stepsToday = today.map { Int($0) }
        activity.stepsLastHour = hour.map { Int($0) }
        return activity
    }

    /// Usual meal and workout times the phone has learned, for the kind of day it is.
    func outlookHabits(now: Date, allDays: Bool = false) -> [String] {
        let weekend = rules.calendar.isDateInWeekend(now)
        func percent(_ f: Double) -> String { "\(Int((f * 100).rounded()))% of days" }
        func kind(_ isWeekend: Bool) -> String { isWeekend ? "weekends" : "weekdays" }
        var lines = mealHabits.filter { allDays || $0.weekend == weekend }.map { "Usually eats around \($0.timeString) on \(kind($0.weekend)) (\(percent($0.frequency)))" }
        lines += workoutHabits.filter { allDays || $0.weekend == weekend }.map {
            "Often exercises around \(String(format: "%d:%02d", $0.minuteOfDay / 60, $0.minuteOfDay % 60)) on \(kind($0.weekend)) (\(percent($0.frequency)))"
        }
        return lines
    }

    /// Two weeks in a page: days, hourly medians, lows and highs, rides and steps. For the habit study.
    func outlookHistory(now: Date, days: Int = 14) async -> String? {
        let start = now.addingTimeInterval(-Double(days) * 86400)
        let glucose: [AOGlucosePoint] = (try? await AOTimeLimit.run(seconds: 45) { [weak self] () async throws -> [AOGlucosePoint] in
            try await self?.historyGlucose(start: start, end: now) ?? []
        }) ?? []
        guard glucose.count >= 288 * 3 else { return nil }
        var lines = [await assistantHistory(days: days)]
        lines += AOHabitStudy.episodes(glucose, calendar: rules.calendar)
        let f = AOOutlookPrompt.formatter(rules.calendar, "EEE MM-dd")
        let moves = daySummaries.filter { $0.day >= start }.sorted { $0.day < $1.day }.map { d -> String in
            var parts: [String] = []
            if d.morningRide { parts.append("morning ride") }
            if let m = d.afternoonRideMinute { parts.append(String(format: "ride at %d:%02d", m / 60, m % 60)) }
            if let steps = d.steps { parts.append("\(Int(steps)) steps") }
            return f.string(from: d.day) + ": " + (parts.isEmpty ? "no activity data" : parts.joined(separator: ", "))
        }
        if !moves.isEmpty { lines.append("Activity by day:\n" + moves.joined(separator: "\n")) }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Claude chat

extension AdaptiveOverrideManager: AOAssistantHost {
    func assistantStatus() async -> String {
        let now = Date()
        let glucose = ((try? await AOTimeLimit.run(seconds: 20) { [glucoseStore] () async throws -> [StoredGlucoseSample] in
            try await glucoseStore.getGlucoseSamples(start: now.addingTimeInterval(-25 * 3600), end: now)
        }) ?? []).map(Self.point)
        let doses = ((try? await AOTimeLimit.run(seconds: 20) { [doseStore] () async throws -> [DoseEntry] in
            try await doseStore.getDoses(start: now.addingTimeInterval(-28 * 3600), end: now)
        }) ?? []).map(Self.dose)
        let carbs: [AOCarbEntry] = await AOTimeLimit.run(seconds: 20, fallback: []) { [weak self] () async -> [AOCarbEntry] in
            guard let self else { return [] }
            return (try? await self.historyCarbs(start: now.addingTimeInterval(-6 * 3600), end: now)) ?? []
        }
        let forecast: [AOGlucosePoint] = await AOTimeLimit.run(seconds: 15, fallback: []) { [weak self] () async -> [AOGlucosePoint] in
            guard let self else { return [] }
            return await self.loopForecast(now: now)
        }
        let hour = rules.calendar.component(.hour, from: now)
        let current = loopManager.settings.scheduleOverride.flatMap { $0.hasFinished(relativeTo: now) ? nil : $0 }
        let ownID = ownSyncIdentifier
        let ownScale = current.flatMap { $0.syncIdentifier == ownID ? $0.settings.insulinNeedsScaleFactor : nil }
        let s = status
        let snapshot = AOClaude.Snapshot(
            now: now, glucose: glucose, doses: doses, carbs: carbs,
            insulinOnBoard: AOInsulinModel.onBoard(doses.filter { $0.start <= now }, at: now),
            typicalInsulinOnBoard: typicalIOB[hour], isf: isf(at: now), basal: basal(at: now), target: scheduledTarget(at: now),
            range: AOClaude.range(config), currentScale: ownScale ?? 1.0,
            activeSignals: s.activeSignals.map(\.displayName), otherAdjustments: [], dayForecast: s.dayForecast,
            siteAgeHours: nil, siteFailureSuspected: s.siteFailureSuspected,
            stepsLast2h: nil, lastNight: nil, forecast: forecast, calendar: rules.calendar)
        var lines = [AOClaude.userPrompt(snapshot)]
        lines.append("Adaptive Adjustments now: \(s.lastDecision)")
        if let claude = s.claude { lines.append("Claude line in settings: \(claude)") }
        if current != nil && ownScale == nil {
            lines.append("One of his own overrides or presets is on, so Adaptive Adjustments isn't changing anything until it ends.")
        }
        if let until = workoutPrepUntil, until > now {
            lines.append("Workout soon is on until \(AOAssistantAction.time(until, now: now, calendar: rules.calendar)).")
        }
        if let ahead = await AOOutlookCenter.shared.chatText(now: now) { lines.append(ahead) }
        return lines.joined(separator: "\n")
    }

    func assistantSettings() -> String {
        let c = config
        let r = AOClaude.range(c)
        let algorithm = OrefDosingSettings.isActive ? "OpenAPS dosing" : "Loop dosing"
        return "\(algorithm); Adaptive Adjustments \(c.enabled ? "on" : "off")"
            + (c.enabled ? (c.mode == .automatic ? ", Automatic (applies changes)" : ", Suggest mode (notifications only, nothing applied)") : "")
            + "; Claude automatic decisions \(c.useClaude ? "on" : "off"); limits \(AODecisionEngine.percent(r.lowerBound))–\(AODecisionEngine.percent(r.upperBound))."
    }

    func assistantHistory(days: Int) async -> String {
        let now = Date()
        let calendar = rules.calendar
        let start = calendar.startOfDay(for: now.addingTimeInterval(-Double(max(days, 1) - 1) * 86400))
        let glucose: [AOGlucosePoint] = (try? await AOTimeLimit.run(seconds: 45) { [weak self] () async throws -> [AOGlucosePoint] in
            try await self?.historyGlucose(start: start, end: now) ?? []
        }) ?? []
        let doses: [AOInsulinDose] = (try? await AOTimeLimit.run(seconds: 45) { [weak self] () async throws -> [AOInsulinDose] in
            try await self?.historyDoses(start: start.addingTimeInterval(-6 * 3600), end: now) ?? []
        }) ?? []
        guard !glucose.isEmpty else { return "No glucose history could be read (Apple Health may be locked)." }
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MM-dd"
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }
        var lines = ["Day: in range 70-180 / below 70 / above 180 / average mg/dL / insulin"]
        var day = start
        while day < now, let next = calendar.date(byAdding: .day, value: 1, to: day) {
            let values = glucose.filter { $0.date >= day && $0.date < next }.map(\.mgdl)
            let insulin = doses.reduce(0.0) { $0 + AOPatternLearner.units(of: $1, in: day..<min(next, now)) }
            if let m = AOGlucoseMetrics.compute(values, days: 1) {
                lines.append("\(f.string(from: day)): \(pct(m.timeInRange)) / \(pct(m.below70)) / \(pct(m.above180)) / \(Int(m.mean.rounded())) / \(String(format: "%.1f", insulin)) U")
            } else {
                lines.append("\(f.string(from: day)): not enough CGM data")
            }
            day = next
        }
        var hourly: [String] = []
        for hour in 0..<24 {
            let v = glucose.filter { calendar.component(.hour, from: $0.date) == hour }.map(\.mgdl).sorted()
            if !v.isEmpty { hourly.append("\(String(format: "%02d", hour)):00 \(Int(v[v.count / 2].rounded()))") }
        }
        lines.append("Median by hour of day: " + hourly.joined(separator: ", "))
        return lines.joined(separator: "\n")
    }

    /// Memory notes and upcoming plans, for the 5-minute decisions.
    func decisionNotes(now: Date) -> [String] {
        var notes = AOAssistantStore.memory.map(\.text)
        for plan in AOAssistantStore.plans where plan.end > now {
            let start = AOAssistantAction.time(plan.start, now: now, calendar: rules.calendar)
            let end = AOAssistantAction.time(plan.end, now: now, calendar: rules.calendar)
            let why = plan.reason.isEmpty ? "" : " (\(plan.reason))"
            notes.append("Planned: \(AODecisionEngine.percent(plan.scale)) from \(start) to \(end)\(why)")
        }
        return notes
    }

    func assistantRange() -> ClosedRange<Double> { AOClaude.range(config) }
    func assistantMemory() -> [AOMemoryNote] { AOAssistantStore.memory }

    func assistantRemember(_ text: String) -> Result<AOMemoryNote, AOAssistantError> {
        switch AOMemoryNote.adding(text, to: AOAssistantStore.memory, now: Date()) {
        case .success(let notes):
            AOAssistantStore.memory = notes
            return notes.last.map { .success($0) } ?? .failure(AOAssistantError("Not saved."))
        case .failure(let error):
            return .failure(error)
        }
    }

    func assistantForget(_ id: String) -> Bool {
        let before = AOAssistantStore.memory
        AOAssistantStore.memory = before.filter { $0.id != id }
        return AOAssistantStore.memory.count < before.count
    }

    func assistantPlans() -> [AOAssistantPlan] { AOAssistantStore.plans.filter { $0.end > Date() } }
    func assistantDecisions() -> [AOClaudeDecision] { AOAssistantStore.decisions }

    func cancelPlan(id: String) {
        AOAssistantStore.plans = AOAssistantStore.plans.filter { $0.id != id }
        Task { await update() }
    }

    func assistantPerform(_ action: AOAssistantAction) async -> Result<String, AOAssistantError> {
        let now = Date()
        switch action {
        case .plan(let scale, let start, let end, let reason):
            let c = config
            guard c.enabled else {
                return .failure(AOAssistantError("Adaptive Adjustments is off, so a plan can't apply. Turn it on in Settings first."))
            }
            guard AOClaude.range(c).contains(scale) else {
                return .failure(AOAssistantError("That's outside your limits now."))
            }
            let plan = AOAssistantPlan(id: UUID().uuidString, scale: scale, start: start, end: end, reason: reason)
            AOAssistantStore.plans = AOAssistantPlan.adding(plan, to: AOAssistantStore.plans, now: now)
            Task { await update() }
            var text = "Plan saved."
            if c.mode == .suggest { text += " Adaptive Adjustments is in Suggest mode, so it will notify you rather than change anything." }
            return .success(text)
        case .clearPlans:
            AOAssistantStore.plans = []
            Task { await update() }
            return .success("All plans cancelled.")
        case .workoutSoon:
            startWorkoutPrep(at: now)
            return .success("Workout soon is on.")
        case .cancelWorkoutSoon:
            cancelWorkoutPrep()
            return .success("Workout soon cancelled.")
        case .log(let kind):
            addLog(kind, at: now)
            return .success("Logged: \(kind.displayName).")
        case .siteChange(let location):
            logSiteChange(location: location, at: now)
            return .success("Site change logged.")
        }
    }
}
