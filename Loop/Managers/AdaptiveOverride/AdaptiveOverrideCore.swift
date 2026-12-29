//
//  AdaptiveOverrideCore.swift
//  Loop
//
//  Pure, HealthKit-free logic for the adaptive override layer:
//   - which lifestyle / physiology / site signals are active at a given time
//   - meal detection from glucose (no carb data needed)
//   - the real-time decision, under hard safety limits
//
//  Nothing in here touches dosing directly. The output is an `insulinNeedsScaleFactor`
//  that Loop's existing override mechanism applies to basal, ISF and carb ratio.
//

import Foundation

// MARK: - Input data

struct AOGlucosePoint: Equatable {
    let date: Date
    let mgdl: Double
}

struct AOInsulinDose: Equatable {
    let start: Date
    let end: Date
    let units: Double
    /// True for boluses (manual or automatic), false for basal / temp basal delivery.
    var isBolus: Bool = false
    /// True only for boluses the user gave (not Loop's automatic boluses).
    var isManual: Bool = false
}

struct AOWorkout: Equatable {
    let start: Date
    let end: Date
    var duration: TimeInterval { end.timeIntervalSince(start) }
}

struct AOSleepInterval: Equatable {
    let start: Date
    let end: Date
}

struct AOSleepNight: Equatable {
    let wake: Date
    let asleepDuration: TimeInterval
    /// When the night's first sleep started (nil when not known).
    var bedtime: Date? = nil
}

/// A night told from phone steps: the long quiet stretch before getting up.
struct AOStepNight: Equatable {
    /// Start of the first quiet hour; nil when the quiet stretch runs back past the data looked at.
    let bedtime: Date?
    let wake: Date
}

/// A single physiology reading (HRV in ms, resting heart rate in bpm, wrist temperature in °C).
struct AOMetricSample: Equatable {
    let date: Date
    let value: Double
}

struct AOSiteChange: Codable, Equatable {
    let date: Date
    /// Body location, if the user logged one.
    var location: String?
}

enum AOLogKind: String, Codable, CaseIterable {
    case alcohol, illness, stress

    var displayName: String {
        switch self {
        case .alcohol: return "Alcohol"
        case .illness: return "Feeling sick"
        case .stress: return "Stressed"
        }
    }
}

struct AOLogEntry: Codable, Equatable {
    let kind: AOLogKind
    let date: Date
}

/// Everything the signal rules look at, besides glucose and insulin.
struct AOContext {
    var workouts: [AOWorkout] = []
    var nights: [AOSleepNight] = []
    var siteChanges: [AOSiteChange] = []
    var hrv: [AOMetricSample] = []
    var restingHeartRate: [AOMetricSample] = []
    var wristTemperature: [AOMetricSample] = []
    var logs: [AOLogEntry] = []
    var meals: [Date] = []
    /// Step counts (hourly totals from Health, plus a live pedometer top-up for the last 2 h).
    var steps: [AOMetricSample] = []
    /// Your usual bedtime, as time after the noon before waking (23:30 is 11.5 h); nil until
    /// there are enough nights. Worked out once a day when learning (see `usualBedtime`).
    var usualBedtime: TimeInterval? = nil
    /// The phone's live motion log could be read, so rides and runs show up even with Health locked.
    var motionReadable = false
}

// MARK: - Signals

struct AOSignal: Hashable, Codable, Comparable {
    let id: String

    static let exerciseEarly = AOSignal(id: "exerciseEarly")
    static let exerciseLate = AOSignal(id: "exerciseLate")
    static let shortSleep = AOSignal(id: "shortSleep")
    static let newSite = AOSignal(id: "siteNew")
    static let oldSite = AOSignal(id: "siteOld")
    static let lowHRV = AOSignal(id: "lowHRV")
    static let elevatedRestingHR = AOSignal(id: "elevatedRestingHR")
    static let elevatedTemperature = AOSignal(id: "elevatedTemperature")
    static let alcohol = AOSignal(id: "alcohol")
    static let illness = AOSignal(id: "illness")
    static let stress = AOSignal(id: "stress")
    static let weekend = AOSignal(id: "weekend")
    /// 1,000+ steps in the last 2 hours (walking around, errands).
    static let recentMovement = AOSignal(id: "recentMovement")
    /// The first 3 hours after you get up, whenever that is ("feet on the floor"): insulin needs
    /// often rise on waking. Loop's schedule assumes a fixed clock time; this follows your day.
    static let justWoke = AOSignal(id: "justWoke")
    /// The day after going to bed well after your usual time (from phone steps, or sleep data
    /// when there is any). Starts neutral: it does nothing until the learner sees a pattern.
    static let lateNight = AOSignal(id: "lateNight")
    /// Above 180 for 2 h+ with at least your usual insulin on board, and not coming down.
    /// Not learned from hourly buckets like the others (it's picked out by high glucose, so that
    /// would always read as "needed more"): see `AOStuckHighDetector`. Starts neutral.
    static let stuckHigh = AOSignal(id: "stuckHigh")

    static func siteLocation(_ name: String) -> AOSignal {
        AOSignal(id: locationPrefix + name.trimmingCharacters(in: .whitespaces).lowercased())
    }
    private static let locationPrefix = "siteLocation."

    /// Context signals describe "which kind of normal" you're in (weekend, which body site).
    /// They're learned against each other, and ignored when learning the other signals.
    var isContext: Bool { self == .weekend || id.hasPrefix(Self.locationPrefix) }

    var displayName: String {
        switch self {
        case .exerciseEarly: return "Recent exercise"
        case .exerciseLate: return "Exercise earlier (delayed effect)"
        case .shortSleep: return "Short sleep last night"
        case .newSite: return "New site (first 12 h)"
        case .oldSite: return "Site day 3+"
        case .lowHRV: return "Low HRV (stress / strain)"
        case .elevatedRestingHR: return "Raised resting heart rate"
        case .elevatedTemperature: return "Raised wrist temperature"
        case .alcohol: return "Alcohol (logged)"
        case .illness: return "Sick (logged)"
        case .stress: return "Stress (logged)"
        case .weekend: return "Weekend"
        case .recentMovement: return "Moving around (last 2 h)"
        case .justWoke: return "Just woke up (first 3 h)"
        case .lateNight: return "Late night (bed 90+ min later than usual)"
        case .stuckHigh: return "Stuck high (2 h+ above 180 with insulin on board)"
        default:
            if id.hasPrefix(Self.locationPrefix) {
                return "Site: " + id.dropFirst(Self.locationPrefix.count).capitalized
            }
            return id
        }
    }

    static func < (lhs: AOSignal, rhs: AOSignal) -> Bool { lhs.id < rhs.id }
}

struct AOSignalRules {
    var minWorkoutDuration: TimeInterval = 20 * 60
    var exerciseEarlyWindow: TimeInterval = 3 * 3600
    var exerciseLateWindow: TimeInterval = 12 * 3600
    var shortSleepThreshold: TimeInterval = 6 * 3600
    var shortSleepEffectWindow: TimeInterval = 8 * 3600
    var sleepMergeGap: TimeInterval = 2 * 3600
    var minNightDuration: TimeInterval = 2 * 3600
    var newSiteWindow: TimeInterval = 12 * 3600
    var oldSiteAge: TimeInterval = 48 * 3600
    /// Alcohol tends to cause delayed lows; the window starts 2 h after logging and runs overnight.
    var alcoholWindow: ClosedRange<TimeInterval> = (2 * 3600)...(16 * 3600)
    var illnessWindow: TimeInterval = 24 * 3600
    var stressWindow: TimeInterval = 6 * 3600
    var physiologyBaselineDays: Double = 30
    var recentMovementSteps: Double = 1000
    /// "Just woke up": this long after waking. Waking comes from sleep data when there is any,
    /// otherwise from steps: the first hour with `wakeSteps`+ after `quietHours`+ hours under `quietSteps`.
    var justWokeWindow: TimeInterval = 3 * 3600
    var quietHours = 5
    var quietSteps: Double = 30
    var wakeSteps: Double = 60
    /// Getting up briefly in the night (one hour under this many steps between quiet stretches)
    /// doesn't end the night when working out bedtime.
    var nightInterruptionSteps: Double = 300
    /// "Late night": bedtime this much later than your usual one; active this long after waking.
    var lateNightMargin: TimeInterval = 90 * 60
    var lateNightEffectWindow: TimeInterval = 8 * 3600
    var bedtimeBaselineDays = 28
    var minBedtimeNights = 7
    var minBaselineSamples = 7
    var calendar = Calendar.current

    // MARK: Sleep

    /// Groups raw asleep intervals (possibly overlapping, from several sources) into nights.
    func nights(from intervals: [AOSleepInterval]) -> [AOSleepNight] {
        let sorted = intervals.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var merged: [AOSleepInterval] = []
        for interval in sorted {
            if let last = merged.last, interval.start <= last.end {
                merged[merged.count - 1] = AOSleepInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }
        var nights: [AOSleepNight] = []
        var clusterStart: Date?
        var clusterEnd: Date?
        var clusterTotal: TimeInterval = 0
        for interval in merged {
            if let end = clusterEnd, interval.start.timeIntervalSince(end) <= sleepMergeGap {
                clusterTotal += interval.end.timeIntervalSince(interval.start)
                clusterEnd = interval.end
            } else {
                if let end = clusterEnd, clusterTotal >= minNightDuration {
                    nights.append(AOSleepNight(wake: end, asleepDuration: clusterTotal, bedtime: clusterStart))
                }
                clusterStart = interval.start
                clusterEnd = interval.end
                clusterTotal = interval.end.timeIntervalSince(interval.start)
            }
        }
        if let end = clusterEnd, clusterTotal >= minNightDuration {
            nights.append(AOSleepNight(wake: end, asleepDuration: clusterTotal, bedtime: clusterStart))
        }
        return nights
    }

    // MARK: Physiology

    enum Deviation { case low, high }

    /// Whether the last 24 h of a metric differs from your own baseline (the 30 days before that).
    func deviates(_ samples: [AOMetricSample], at date: Date, direction: Deviation,
                  minAbsolute: Double, sdMultiplier: Double, minRelative: Double = 0) -> Bool {
        let recentStart = date.addingTimeInterval(-24 * 3600)
        let baselineStart = recentStart.addingTimeInterval(-physiologyBaselineDays * 24 * 3600)
        var recent: [Double] = [], baseline: [Double] = []
        for s in samples {
            if s.date >= recentStart && s.date < date { recent.append(s.value) }
            else if s.date >= baselineStart && s.date < recentStart { baseline.append(s.value) }
        }
        guard !recent.isEmpty, baseline.count >= minBaselineSamples else { return false }
        let r = recent.reduce(0, +) / Double(recent.count)
        let mean = baseline.reduce(0, +) / Double(baseline.count)
        let sd = sqrt(baseline.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(baseline.count - 1))
        let threshold = max(minAbsolute, sdMultiplier * sd, minRelative * abs(mean))
        switch direction {
        case .low: return r < mean - threshold
        case .high: return r > mean + threshold
        }
    }

    // MARK: Waking

    /// When you last got up before `date` (within the last 18 h), or nil if it can't be told.
    func lastWake(before date: Date, context c: AOContext) -> Date? {
        if let night = c.nights.last(where: { $0.wake <= date && date.timeIntervalSince($0.wake) < 18 * 3600 }) {
            return night.wake
        }
        return wakeFromSteps(c.steps, before: date)
    }

    /// Phone steps: the start of the first active hour after a long quiet stretch (overnight).
    /// Hours with no step data count as quiet. Only finished-enough hours are counted: hourly
    /// samples are stamped mid-hour, plus a live top-up stamped just before now.
    func wakeFromSteps(_ samples: [AOMetricSample], before date: Date) -> Date? {
        nightFromSteps(samples, before: date)?.wake
    }

    /// The latest night in phone steps before `date` (looking back `lookbackHours`): waking as in
    /// `wakeFromSteps`, bedtime at the start of the quiet stretch before it. A brief get-up in the
    /// night (one hour under `nightInterruptionSteps` between quiet stretches of 2 h+) is skipped over.
    func nightFromSteps(_ samples: [AOMetricSample], before date: Date, lookbackHours: Int = 18) -> AOStepNight? {
        guard let endHour = calendar.dateInterval(of: .hour, for: date)?.start else { return nil }
        let startHour = endHour.addingTimeInterval(-Double(lookbackHours) * 3600)
        var perHour: [Date: Double] = [:]
        for s in samples where s.date >= startHour && s.date < date {
            guard let hour = calendar.dateInterval(of: .hour, for: s.date)?.start else { continue }
            perHour[hour, default: 0] += s.value
        }
        var hours: [(start: Date, steps: Double)] = []
        var hour = startHour
        while hour <= endHour {
            hours.append((start: hour, steps: perHour[hour] ?? 0))
            hour = hour.addingTimeInterval(3600)
        }
        let stepValues = hours.map { $0.steps }
        var night: AOStepNight?
        var quietRun = 0
        for i in hours.indices {
            let steps = hours[i].steps
            if steps < quietSteps {
                quietRun += 1
            } else {
                if steps >= wakeSteps && quietRun >= quietHours {
                    night = AOStepNight(bedtime: bedtimeIndex(stepValues, quietStart: i - quietRun).map { hours[$0].start },
                                        wake: hours[i].start)
                }
                quietRun = 0
            }
        }
        return night
    }

    /// Index of the first quiet hour of the night whose last quiet stretch starts at `quietStart`,
    /// or nil if the night may have started before the hours looked at.
    private func bedtimeIndex(_ steps: [Double], quietStart: Int) -> Int? {
        var start = quietStart
        while true {
            let gap = start - 1
            guard gap >= 0 else { return nil }
            guard steps[gap] < nightInterruptionSteps else { return start }
            var k = gap - 1, run = 0
            while k >= 0 && steps[k] < quietSteps { run += 1; k -= 1 }
            guard run >= 2 else { return start }
            guard k >= 0 else { return nil }
            start = gap - run
        }
    }

    // MARK: Bedtime

    /// The last night before `date` with a known bedtime and a wake within the last 18 h:
    /// from sleep data when there is any, otherwise from phone steps.
    func lastNight(before date: Date, context c: AOContext) -> (bedtime: Date, wake: Date)? {
        if let night = c.nights.last(where: { $0.wake <= date && date.timeIntervalSince($0.wake) < 18 * 3600 }),
           let bedtime = night.bedtime {
            return (bedtime, night.wake)
        }
        // Look back far enough to see the evening before a long night, up to 8 h after waking.
        guard let night = nightFromSteps(c.steps, before: date, lookbackHours: 30),
              let bedtime = night.bedtime, date.timeIntervalSince(night.wake) < 18 * 3600 else { return nil }
        return (bedtime, night.wake)
    }

    /// Bedtime as time after the noon before waking: 23:30 is 11.5 h, 01:00 is 13 h.
    func bedtimeOffset(_ bedtime: Date, wake: Date) -> TimeInterval {
        bedtime.timeIntervalSince(calendar.startOfDay(for: wake).addingTimeInterval(-12 * 3600))
    }

    /// Your usual bedtime (median over the last `bedtimeBaselineDays` nights before `date`), as
    /// `bedtimeOffset`; nil with fewer than `minBedtimeNights` nights. Heavier than a signal
    /// check, so it's worked out once when learning and stored in the context.
    func usualBedtime(context c: AOContext, before date: Date) -> TimeInterval? {
        let today = calendar.startOfDay(for: date)
        var offsets: [TimeInterval] = []
        for d in 1...max(1, bedtimeBaselineDays) {
            guard let day = calendar.date(byAdding: .day, value: -d, to: today) else { continue }
            // The night that ended on the morning of `day`.
            let probe = day.addingTimeInterval(15 * 3600)
            guard let night = lastNight(before: probe, context: c),
                  calendar.isDate(night.wake, inSameDayAs: day) else { continue }
            offsets.append(bedtimeOffset(night.bedtime, wake: night.wake))
        }
        guard offsets.count >= minBedtimeNights else { return nil }
        let sorted = offsets.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    // MARK: Active signals

    /// Signals active at `date`, each with an identifier for the episode that caused it
    /// (used to count independent episodes when learning).
    func activeSignals(at date: Date, context c: AOContext) -> [AOSignal: Date] {
        var result: [AOSignal: Date] = [:]

        for workout in c.workouts where workout.duration >= minWorkoutDuration {
            let sinceEnd = date.timeIntervalSince(workout.end)
            if date >= workout.start && sinceEnd < exerciseEarlyWindow {
                result[.exerciseEarly] = workout.start
            } else if sinceEnd >= exerciseEarlyWindow && sinceEnd < exerciseLateWindow {
                result[.exerciseLate] = workout.start
            }
        }

        for night in c.nights where night.asleepDuration < shortSleepThreshold {
            let sinceWake = date.timeIntervalSince(night.wake)
            if sinceWake >= 0 && sinceWake < shortSleepEffectWindow {
                result[.shortSleep] = night.wake
            }
        }

        if let site = c.siteChanges.last(where: { $0.date <= date }) {
            let age = date.timeIntervalSince(site.date)
            if age < newSiteWindow { result[.newSite] = site.date }
            else if age >= oldSiteAge { result[.oldSite] = site.date }
            if let location = site.location, !location.isEmpty {
                result[.siteLocation(location)] = site.date
            }
        }

        let day = calendar.startOfDay(for: date)
        if deviates(c.hrv, at: date, direction: .low, minAbsolute: 3, sdMultiplier: 1.0, minRelative: 0.15) {
            result[.lowHRV] = day
        }
        if deviates(c.restingHeartRate, at: date, direction: .high, minAbsolute: 4, sdMultiplier: 1.5) {
            result[.elevatedRestingHR] = day
        }
        if deviates(c.wristTemperature, at: date, direction: .high, minAbsolute: 0.5, sdMultiplier: 2.0) {
            result[.elevatedTemperature] = day
        }

        for log in c.logs {
            let since = date.timeIntervalSince(log.date)
            switch log.kind {
            case .alcohol where alcoholWindow.contains(since): result[.alcohol] = log.date
            case .illness where since >= 0 && since < illnessWindow: result[.illness] = log.date
            case .stress where since >= 0 && since < stressWindow: result[.stress] = log.date
            default: break
            }
        }

        if AOSignalRules.steps(in: c.steps, before: date) >= recentMovementSteps {
            result[.recentMovement] = calendar.dateInterval(of: .hour, for: date)?.start ?? date
        }

        if let wake = lastWake(before: date, context: c), date.timeIntervalSince(wake) < justWokeWindow {
            result[.justWoke] = wake
        }

        if let usual = c.usualBedtime, let night = lastNight(before: date, context: c),
           date.timeIntervalSince(night.wake) < lateNightEffectWindow,
           bedtimeOffset(night.bedtime, wake: night.wake) >= usual + lateNightMargin {
            result[.lateNight] = night.wake
        }

        // Weekend is not used as a signal: in simulation it produced false patterns
        // (e.g. "40% less insulin on weekends" with no real effect), and on real data it showed none.
        return result
    }
}

// MARK: - Meal detection (no carb data)

struct AOMealDetector {
    /// Rise (mg/dL) within `riseWindow` that counts as a meal.
    var minRise = 40.0
    var riseWindow: TimeInterval = 60 * 60
    /// A manual bolus given at or below this glucose is treated as a meal bolus (not a correction).
    var mealBolusMaxGlucose = 150.0
    var minMealBolus = 1.0
    var dedupeWindow: TimeInterval = 90 * 60

    func meals(glucose: [AOGlucosePoint], doses: [AOInsulinDose]) -> [Date] {
        let g = glucose.sorted { $0.date < $1.date }
        var starts: [Date] = []

        // 1. Glucose rises: from a point, does glucose climb ≥ minRise within the window?
        var i = 0
        while i < g.count {
            var j = i + 1
            var found: Int?
            while j < g.count && g[j].date.timeIntervalSince(g[i].date) <= riseWindow {
                if g[j].mgdl - g[i].mgdl >= minRise { found = j; break }
                j += 1
            }
            if let peakIndex = found {
                starts.append(g[i].date)
                // Skip past this rise so one meal isn't detected many times.
                var k = peakIndex
                while k + 1 < g.count && g[k + 1].mgdl >= g[k].mgdl { k += 1 }
                i = k + 1
            } else {
                i += 1
            }
        }

        // 2. Meal boluses: manual bolus at non-high glucose.
        for dose in doses where dose.isManual && dose.isBolus && dose.units >= minMealBolus {
            if let bg = g.last(where: { $0.date <= dose.start && dose.start.timeIntervalSince($0.date) < 15 * 60 }),
               bg.mgdl <= mealBolusMaxGlucose {
                starts.append(dose.start)
            }
        }

        // Dedupe, keeping the earliest in each cluster (bolus usually precedes the rise).
        var result: [Date] = []
        for s in starts.sorted() {
            if let last = result.last, s.timeIntervalSince(last) < dedupeWindow { continue }
            result.append(s)
        }
        return result
    }

    /// Hours around meals are left out of learning: meal insulin and carb-count errors are noise.
    static func isNearMeal(_ date: Date, meals: [Date], before: TimeInterval = 30 * 60, after: TimeInterval = 3 * 3600) -> Bool {
        meals.contains { date >= $0.addingTimeInterval(-before) && date < $0.addingTimeInterval(after) }
    }
}

// MARK: - Apple Health while the phone is locked

/// iOS makes Apple Health unreadable some minutes after the phone locks. The layer then carries on
/// with the last workouts, sleep and steps it read (they age normally), plus live motion, glucose
/// and insulin, which stay readable. Everything keeps working, increases included, as long as
/// live motion can be read (a ride would be seen). Without it, increases stop `increaseWindow`
/// after the last Health read; reductions and every guard carry on.
enum AOHealthFreshness {
    static let increaseWindow: TimeInterval = 60 * 60

    /// `readAt` is the last successful read; nil when there hasn't been one since the app started.
    static func isStale(readAt: Date?, motionReadable: Bool, now: Date) -> Bool {
        isOld(readAt: readAt, now: now) && !motionReadable
    }

    /// Why the total is held at 120%, or nil: with the phone locked this long you're probably asleep
    /// or away from it, so increases still work but stay moderate.
    static func bigIncreaseBlocked(readAt: Date?, now: Date) -> String? {
        isOld(readAt: readAt, now: now) ? "phone locked for over an hour" : nil
    }

    private static func isOld(readAt: Date?, now: Date) -> Bool {
        guard let readAt else { return true }
        return now.timeIntervalSince(readAt) > increaseWindow
    }
}

// MARK: - Real-time decision

struct AOConfig: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable { case suggest, automatic }

    /// How strongly your own history moves dosing. Low protections (no increase while low or
    /// falling, or with a suspected site problem; faster decreases) are the same at every strength.
    enum LearningStrength: String, Codable, CaseIterable {
        case standard
        /// The time-of-day profile learns twice as fast, reaches further and treats an hour as
        /// high-prone sooner; learned patterns are trusted with fewer examples; and the highest
        /// total adjustment is at least 130%. Simulated (person-like world, 6 virtual adults):
        /// time in range +1.84 points vs plain Loop (standard +1.23), above 180 −1.41 (−0.67),
        /// below 70 −0.43 (−0.56), below 54 unchanged — see AdaptiveAdjustmentsValidation/README.md.
        case strong

        var todStepDown: Double { self == .strong ? 0.04 : 0.02 }
        var todStepUp: Double { self == .strong ? 0.03 : 0.015 }
        var todRange: ClosedRange<Double> { self == .strong ? 0.6...1.25 : 0.7...1.15 }
        /// Share of an hour's readings above 180 that makes the hours before it get more insulin.
        var todHighThreshold: Double { self == .strong ? 0.15 : 0.20 }
        var patternShrinkage: Double { self == .strong ? 2.0 : 5.0 }
        var patternMinEpisodes: Int { self == .strong ? 3 : 4 }
        var minimumHighestScale: Double { self == .strong ? 1.3 : 1.0 }
    }

    /// Hard limits no setting can exceed. The defaults below stay at 80–120%; you can widen
    /// them up to these in settings. (In simulation, widening to 50–150% cut lows slightly
    /// more but raised highs — see AdaptiveAdjustmentsValidation/README.md.)
    /// 10%: with 0 the override maths divides by zero (sensitivity and carb ratio are 1/scale),
    /// so "no insulin" is 10% of basal plus the automatic-bolus pause in `AOClaude.pausesAutomaticInsulin`.
    static let absoluteMinScale = 0.1
    static let absoluteMaxScale = 2.0

    var enabled = false
    var mode: Mode = .suggest
    var minScale = 0.8
    var maxScale = 1.2
    var maxStepPerUpdate = 0.05
    var lowGlucoseMgdl = 90.0
    var fallingRateMgdlPerMin = -2.0
    var glucoseStaleAfter: TimeInterval = 15 * 60
    var deadband = 0.03

    /// Off by default: on real data, day-to-day estimates were noise (no carry-over from one day to the next).
    var useAutosens = false
    var autosensRange: ClosedRange<Double> = 0.85...1.15
    var siteFailureAlerts = true
    var preBolusReminders = true
    /// Raise Loop's target after a workout is recorded (Loop backs off on its own; can't overshoot).
    /// Off by default: high targets tend to lead to over-correction later (a roller coaster).
    var postExerciseTarget = false
    var postExerciseTargetMgdl = 150.0
    var postExerciseWindow: TimeInterval = 3 * 3600
    /// Learn a time-of-day profile from where your lows and highs actually happen.
    var useTimeOfDayProfile = true
    /// Learn your usual workout times and prepare beforehand. Off by default: on real data
    /// only ~30% of predicted windows were followed by a workout. Use "Workout soon" instead.
    var autoWorkoutPrep = false
    /// 25% less insulin (basal, and meal boluses via the carb ratio) from up to 90 minutes before:
    /// the combination that worked best around exercise in an AID study (bolus −25% + announce 90 min before).
    var workoutPrepScale = 0.75
    var workoutPrepTargetMgdl = 150.0
    /// Raise the target during workout prep / ride-home prep. Off by default (insulin reduction only).
    var prepRaisesTarget = false
    /// No automatic boluses while a ride/run is detected (and during prep), half-size for 3 h after.
    /// Works with both Loop's and OpenAPS's automatic dosing; manual boluses are not affected.
    var dampAutomaticBolusesAroundActivity = true
    var postActivityBolusFactor = 0.5
    var postActivityWindow: TimeInterval = 3 * 3600
    var workoutPrepDuration: TimeInterval = 2 * 3600
    /// Detect running and cycling live from the iPhone's motion sensors (Health only gets workouts when they end).
    var useMotionDetection = true
    /// After a morning ride, prepare before your usual ride-home time (learned, ~78% accurate on your data).
    var predictRideHome = true
    /// Small learned increase on days that look quiet and sedentary (updated through the day).
    var quietDayAdjustment = true
    /// Raise target when insulin on board is unusually high for the time of day and glucose
    /// isn't rising. Off by default: weak predictor of lows on real data.
    var stackingGuard = false
    /// Signals switched off by you, or automatically by the effectiveness check.
    var disabledSignals: Set<AOSignal> = []
    /// Strong by default (Dec 2026): simulated better on time in range and highs, lows still
    /// below plain Loop. Standard is the previous behaviour.
    var learningStrength: LearningStrength = .strong
    /// In OpenAPS mode, also apply the time-of-day profile (learned from where your lows and highs
    /// happen), not just the activity adjustments. On by default: simulated with OpenAPS dosing,
    /// time in range +1.75 points vs plain OpenAPS (activity only: +1.02), below 70 −0.72 (−0.01).
    /// Other learned patterns stay off in OpenAPS mode (not simulated there).
    var learnedPatternsInOpenAPS = true
    /// Claude sets the insulin-needs percentage every 5 minutes instead of the learned patterns
    /// (see `AOClaude`). Needs an Anthropic API key in settings. Off by default.
    var useClaude = false
    var claudeModel = AOClaude.defaultModel
    /// Your own version of Claude's instructions. nil = `AOClaude.defaultInstructions`. The safety
    /// rules in `AOClaude.safetyRules` are appended to whatever is here and can't be edited away.
    var claudeInstructions: String?

    var effectiveRange: ClosedRange<Double> {
        let lo = min(max(minScale, Self.absoluteMinScale), 1.0)
        let hi = max(min(max(maxScale, learningStrength.minimumHighestScale), Self.absoluteMaxScale), 1.0)
        return lo...hi
    }

    init() {}

    // Tolerant decoding so new fields don't wipe stored settings after an update.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AOConfig()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? d.mode
        minScale = try c.decodeIfPresent(Double.self, forKey: .minScale) ?? d.minScale
        maxScale = try c.decodeIfPresent(Double.self, forKey: .maxScale) ?? d.maxScale
        maxStepPerUpdate = try c.decodeIfPresent(Double.self, forKey: .maxStepPerUpdate) ?? d.maxStepPerUpdate
        lowGlucoseMgdl = try c.decodeIfPresent(Double.self, forKey: .lowGlucoseMgdl) ?? d.lowGlucoseMgdl
        fallingRateMgdlPerMin = try c.decodeIfPresent(Double.self, forKey: .fallingRateMgdlPerMin) ?? d.fallingRateMgdlPerMin
        glucoseStaleAfter = try c.decodeIfPresent(TimeInterval.self, forKey: .glucoseStaleAfter) ?? d.glucoseStaleAfter
        deadband = try c.decodeIfPresent(Double.self, forKey: .deadband) ?? d.deadband
        useAutosens = try c.decodeIfPresent(Bool.self, forKey: .useAutosens) ?? d.useAutosens
        autosensRange = try c.decodeIfPresent(ClosedRange<Double>.self, forKey: .autosensRange) ?? d.autosensRange
        siteFailureAlerts = try c.decodeIfPresent(Bool.self, forKey: .siteFailureAlerts) ?? d.siteFailureAlerts
        preBolusReminders = try c.decodeIfPresent(Bool.self, forKey: .preBolusReminders) ?? d.preBolusReminders
        disabledSignals = try c.decodeIfPresent(Set<AOSignal>.self, forKey: .disabledSignals) ?? d.disabledSignals
        postExerciseTarget = try c.decodeIfPresent(Bool.self, forKey: .postExerciseTarget) ?? d.postExerciseTarget
        postExerciseTargetMgdl = try c.decodeIfPresent(Double.self, forKey: .postExerciseTargetMgdl) ?? d.postExerciseTargetMgdl
        postExerciseWindow = try c.decodeIfPresent(TimeInterval.self, forKey: .postExerciseWindow) ?? d.postExerciseWindow
        useTimeOfDayProfile = try c.decodeIfPresent(Bool.self, forKey: .useTimeOfDayProfile) ?? d.useTimeOfDayProfile
        autoWorkoutPrep = try c.decodeIfPresent(Bool.self, forKey: .autoWorkoutPrep) ?? d.autoWorkoutPrep
        workoutPrepScale = try c.decodeIfPresent(Double.self, forKey: .workoutPrepScale) ?? d.workoutPrepScale
        workoutPrepTargetMgdl = try c.decodeIfPresent(Double.self, forKey: .workoutPrepTargetMgdl) ?? d.workoutPrepTargetMgdl
        workoutPrepDuration = try c.decodeIfPresent(TimeInterval.self, forKey: .workoutPrepDuration) ?? d.workoutPrepDuration
        stackingGuard = try c.decodeIfPresent(Bool.self, forKey: .stackingGuard) ?? d.stackingGuard
        useMotionDetection = try c.decodeIfPresent(Bool.self, forKey: .useMotionDetection) ?? d.useMotionDetection
        predictRideHome = try c.decodeIfPresent(Bool.self, forKey: .predictRideHome) ?? d.predictRideHome
        quietDayAdjustment = try c.decodeIfPresent(Bool.self, forKey: .quietDayAdjustment) ?? d.quietDayAdjustment
        prepRaisesTarget = try c.decodeIfPresent(Bool.self, forKey: .prepRaisesTarget) ?? d.prepRaisesTarget
        dampAutomaticBolusesAroundActivity = try c.decodeIfPresent(Bool.self, forKey: .dampAutomaticBolusesAroundActivity) ?? d.dampAutomaticBolusesAroundActivity
        postActivityBolusFactor = try c.decodeIfPresent(Double.self, forKey: .postActivityBolusFactor) ?? d.postActivityBolusFactor
        postActivityWindow = try c.decodeIfPresent(TimeInterval.self, forKey: .postActivityWindow) ?? d.postActivityWindow
        learningStrength = try c.decodeIfPresent(LearningStrength.self, forKey: .learningStrength) ?? d.learningStrength
        learnedPatternsInOpenAPS = try c.decodeIfPresent(Bool.self, forKey: .learnedPatternsInOpenAPS) ?? d.learnedPatternsInOpenAPS
        useClaude = try c.decodeIfPresent(Bool.self, forKey: .useClaude) ?? d.useClaude
        claudeModel = try c.decodeIfPresent(String.self, forKey: .claudeModel) ?? d.claudeModel
        claudeInstructions = try c.decodeIfPresent(String.self, forKey: .claudeInstructions) ?? d.claudeInstructions
    }
}

enum AODecision: Equatable {
    case apply(scale: Double, reasons: [String])
    case clear(reason: String)
    case noChange(reason: String)
}

struct AODecisionInput {
    var now: Date
    var activeSignals: Set<AOSignal>
    var factors: AOLearnedFactors
    var autosens: Double = 1.0
    var recentGlucose: [AOGlucosePoint]
    var siteFailureSuspected = false
    /// Neither Apple Health nor live motion can tell what you've been doing (see `AOHealthFreshness`):
    /// reductions only.
    var healthDataStale = false
    var currentOwnScale: Double?
    var otherOverrideActive = false
    /// Multipliers from the time-of-day profile, workout prep and stacking guard, with reasons.
    var extraFactors: [(reason: String, factor: Double)] = []
    /// Minimum target to set (mg/dL), e.g. after exercise. nil = keep your normal target.
    var targetFloor: Double?
    /// Minutes already spent under 50% in the last 4 hours (see `AODeepReduction`).
    var deepReductionMinutes: Double = 0
    /// Why the total may not go above 120% right now, or nil if it may (see `AOClaude.bigIncreaseBlocked`).
    var bigIncreaseBlocked: String?
}

/// Limits on going below 50%. Too little insulin for too long is dangerous in its own right (high
/// glucose, then ketones), so a deep cut is only for avoiding a low, and only for a while.
struct AODeepReduction: Codable, Equatable {
    static let threshold = 0.5
    static let window: TimeInterval = 4 * 3600
    static let maxMinutes = 90.0
    /// At or above this and not falling fast, there's no low to avoid.
    static let highGlucose = 180.0
    /// Updates further apart than this don't count as one stretch.
    private static let maxGap: TimeInterval = 15 * 60

    struct Span: Codable, Equatable { var start: Date; var end: Date }
    private(set) var spans: [Span] = []

    /// Call at each update with the percentage that was in force since the last one.
    mutating func record(scale: Double?, at now: Date) {
        spans.removeAll { $0.end < now.addingTimeInterval(-Self.window) }
        guard let scale, scale < Self.threshold - 1e-9 else { return }
        if let last = spans.last, now >= last.end, now.timeIntervalSince(last.end) <= Self.maxGap {
            spans[spans.count - 1].end = now
        } else {
            spans.append(Span(start: now, end: now))
        }
    }

    func minutes(at now: Date) -> Double {
        let from = now.addingTimeInterval(-Self.window)
        return spans.reduce(0) { $0 + max(0, min($1.end, now).timeIntervalSince(max($1.start, from))) } / 60
    }
}

struct AODecisionEngine {
    var config: AOConfig

    func decide(_ input: AODecisionInput) -> AODecision {
        guard config.enabled else {
            return input.currentOwnScale == nil ? .noChange(reason: "Disabled") : .clear(reason: "Disabled")
        }
        if input.otherOverrideActive {
            return .noChange(reason: "Another override is active")
        }

        let sorted = input.recentGlucose.sorted { $0.date < $1.date }
        guard let latest = sorted.last, input.now.timeIntervalSince(latest.date) <= config.glucoseStaleAfter else {
            return .clear(reason: "No recent glucose")
        }
        var rate: Double?
        if sorted.count >= 2 {
            let prev = sorted[sorted.count - 2]
            let minutes = latest.date.timeIntervalSince(prev.date) / 60
            if minutes >= 4 && minutes <= 16 { rate = (latest.mgdl - prev.mgdl) / minutes }
        }

        var target = 1.0
        var reasons: [String] = []
        for signal in input.activeSignals.sorted() where !config.disabledSignals.contains(signal) {
            let f = input.factors.factor(for: signal)
            if abs(f - 1.0) >= 0.01 {
                target *= f
                reasons.append("\(signal.displayName): \(Self.percent(f))")
            }
        }
        if config.useAutosens {
            let a = min(max(input.autosens, config.autosensRange.lowerBound), config.autosensRange.upperBound)
            if abs(a - 1.0) >= 0.01 {
                target *= a
                reasons.append("Recent sensitivity: \(Self.percent(a))")
            }
        }

        for extra in input.extraFactors where abs(extra.factor - 1.0) >= 0.01 {
            target *= extra.factor
            reasons.append("\(extra.reason): \(Self.percent(extra.factor))")
        }
        if let floor = input.targetFloor {
            reasons.append("Target raised to \(Int(floor))")
        }

        let range = config.effectiveRange
        target = min(max(target, range.lowerBound), range.upperBound)

        let lowOrFalling = latest.mgdl < config.lowGlucoseMgdl || (rate.map { $0 <= config.fallingRateMgdlPerMin } ?? false)
        if lowOrFalling && target > 1.0 {
            target = 1.0
            reasons.append("Increase blocked: glucose low or falling")
        }
        if input.siteFailureSuspected && target > 1.0 {
            // More insulin into a failing site doesn't help and stacks up for when it's fixed.
            target = 1.0
            reasons.append("Increase blocked: possible site problem")
        }
        if input.healthDataStale && target > 1.0 {
            // A workout or other change may have been missed, so don't add insulin on old information.
            target = 1.0
            reasons.append("Increase paused: no activity data while the phone is locked")
        }

        if let why = input.bigIncreaseBlocked, target > AOClaude.bigIncrease {
            target = AOClaude.bigIncrease
            reasons.append("Held at \(Self.percent(target)): \(why)")
        }

        let fallingFast = rate.map { $0 <= config.fallingRateMgdlPerMin } ?? false
        var deepCutEnded = false
        if target < AODeepReduction.threshold {
            if latest.mgdl >= AODeepReduction.highGlucose && !fallingFast {
                deepCutEnded = true
                reasons.append("Held at \(Self.percent(AODeepReduction.threshold)): glucose is \(Int(AODeepReduction.highGlucose)) or higher")
            } else if input.deepReductionMinutes >= AODeepReduction.maxMinutes {
                deepCutEnded = true
                reasons.append("Held at \(Self.percent(AODeepReduction.threshold)): already lower for \(Int(AODeepReduction.maxMinutes)) min in the last 4 h")
            }
            if deepCutEnded { target = AODeepReduction.threshold }
        }

        let current = input.currentOwnScale ?? 1.0
        // Going below 100% is the protective direction (avoiding a low), so it's applied in full.
        // Unwinding an increase back toward 100% still eases off in steps, and increases always ramp.
        let downStep = lowOrFalling ? config.maxStepPerUpdate * 2 : config.maxStepPerUpdate
        let floor = target < 1.0 ? target : current - downStep
        // Coming back from a deep cut is quicker up to 80%, so insulin isn't short for long after the
        // risk has passed. From 80% up, and while low or falling, it's the normal step.
        var ceiling = current + config.maxStepPerUpdate
        if !lowOrFalling { ceiling = max(ceiling, min(0.8, current + 0.2)) }
        if deepCutEnded { ceiling = max(ceiling, AODeepReduction.threshold) }
        let stepped = min(max(target, floor), ceiling)

        if abs(stepped - 1.0) < config.deadband && abs(target - 1.0) < config.deadband {
            if input.targetFloor != nil {
                // Target-only override (e.g. after exercise).
                return .apply(scale: 1.0, reasons: reasons)
            }
            return input.currentOwnScale == nil ? .noChange(reason: "No adjustment needed") : .clear(reason: "Signals ended")
        }
        if let own = input.currentOwnScale, abs(stepped - own) < 0.005 {
            return .noChange(reason: "Already at target")
        }
        return .apply(scale: (stepped * 100).rounded() / 100, reasons: reasons)
    }

    static func percent(_ f: Double) -> String { "\(Int((f * 100).rounded()))%" }
}

// MARK: - Site failure detection

struct AOSiteFailureDetector {
    var minGlucose = 200.0
    var window: TimeInterval = 2 * 3600
    /// Insulin delivered over the window vs scheduled basal for it.
    var minInsulinRatio = 1.5
    var maxDropAllowed = 10.0

    /// High and not coming down despite extra insulin, with no meal to explain it.
    func suspected(now: Date, glucose: [AOGlucosePoint], doses: [AOInsulinDose],
                   scheduledBasalUnits: Double, meals: [Date]) -> Bool {
        let g = glucose.sorted { $0.date < $1.date }
        guard let latest = g.last, now.timeIntervalSince(latest.date) < 15 * 60, latest.mgdl >= minGlucose,
              let earlier = g.last(where: { $0.date <= now.addingTimeInterval(-window) }),
              now.timeIntervalSince(earlier.date) < window + 20 * 60 else { return false }
        if meals.contains(where: { $0 >= now.addingTimeInterval(-3 * 3600) && $0 <= now }) { return false }
        guard latest.mgdl >= earlier.mgdl - maxDropAllowed else { return false }
        // Glucose must have stayed high the whole window, not just spiked at the end.
        guard g.filter({ $0.date >= earlier.date }).allSatisfy({ $0.mgdl >= minGlucose - 30 }) else { return false }
        let range = now.addingTimeInterval(-window)..<now
        let delivered = doses.reduce(0.0) { $0 + AOPatternLearner.units(of: $1, in: range) }
        return scheduledBasalUnits > 0 && delivered >= minInsulinRatio * scheduledBasalUnits
    }
}

// MARK: - Stuck high

/// "Stuck high": above `thresholdMgdl` for `minDuration` or more, at least the usual insulin on
/// board for the time of day, and not coming down over the last 30 minutes. It may be temporary
/// resistance (stress, a sticky site, being unwell) — or a meal, or insulin that is about to
/// land, which is how corrections turn into lows.
///
/// So it is judged only by what happened *after* past episodes, never by how high they were:
/// a low within `lowWindow` counts as "needed less" (`lowEstimate`), still high `checkAfter`
/// later with no low counts as "needed more" (`stillHighEstimate`), anything else as "about
/// right". Episodes with a meal around them are left out. The estimates then go through the
/// pattern learner's usual rules (needs a few episodes, median, shrunk toward 100%, clamped),
/// and the live adjustment through all the usual guards (no increase while low or falling or
/// with a suspected site problem, overall limits, 5% steps).
struct AOStuckHighDetector {
    var thresholdMgdl = 180.0
    var minDuration: TimeInterval = 2 * 3600
    /// Glucose this much lower than 30 minutes ago counts as coming down (signal off).
    var maxDropOver30Min = 5.0
    /// Readings further apart than this end a high stretch.
    var maxGap: TimeInterval = 20 * 60
    /// Insulin on board needed at least: the usual for that hour, and never less than this.
    var minIOB = 2.0
    var lowWindow: TimeInterval = 5 * 3600
    var checkAfter: TimeInterval = 3 * 3600
    var stillHighEstimate = 1.15
    var lowEstimate = 0.85

    struct Episode: Equatable {
        /// When the high stretch began (identifies the episode).
        let stretchStart: Date
        /// When the signal first came on in it.
        let onset: Date
    }

    func requiredIOB(typical: Double?) -> Double { max(minIOB, typical ?? 0) }

    /// Signal on at `now`: the start of the high stretch, else nil.
    func activeStretch(now: Date, glucose: [AOGlucosePoint], doses: [AOInsulinDose], requiredIOB: Double) -> Date? {
        let g = glucose.filter { $0.date <= now }.sorted { $0.date < $1.date }
        guard let latest = g.last, now.timeIntervalSince(latest.date) <= 15 * 60, latest.mgdl > thresholdMgdl else { return nil }
        var start = latest.date
        for p in g.dropLast().reversed() {
            guard p.mgdl > thresholdMgdl, start.timeIntervalSince(p.date) <= maxGap else { break }
            start = p.date
        }
        guard notComingDown(latest: latest, sorted: g),
              now.timeIntervalSince(start) >= minDuration,
              AOInsulinModel.onBoard(doses.filter { $0.start <= now }, at: now) >= requiredIOB else { return nil }
        return start
    }

    private func notComingDown(latest: AOGlucosePoint, sorted g: [AOGlucosePoint]) -> Bool {
        guard let earlier = g.last(where: { $0.date <= latest.date.addingTimeInterval(-30 * 60) }),
              latest.date.timeIntervalSince(earlier.date) <= 45 * 60 else { return false }
        return latest.mgdl >= earlier.mgdl - maxDropOver30Min
    }

    /// Past episodes (one per high stretch, at the first moment the signal came on).
    func episodes(glucose: [AOGlucosePoint], doses: [AOInsulinDose], requiredIOB: (Date) -> Double) -> [Episode] {
        let g = glucose.sorted { $0.date < $1.date }
        let d = doses.sorted { $0.start < $1.start }
        var result: [Episode] = []
        var stretchStart: Date?
        var counted = false
        var doseLow = 0
        for i in g.indices {
            let p = g[i]
            if p.mgdl > thresholdMgdl {
                if stretchStart == nil || i == 0 || p.date.timeIntervalSince(g[i - 1].date) > maxGap || g[i - 1].mgdl <= thresholdMgdl {
                    stretchStart = p.date
                    counted = false
                }
            } else {
                stretchStart = nil
                continue
            }
            guard let start = stretchStart, !counted, p.date.timeIntervalSince(start) >= minDuration,
                  notComingDown(latest: p, sorted: Array(g[max(0, i - 12)...i])) else { continue }
            // Insulin on board at this moment (doses from the last 7 h are enough).
            while doseLow < d.count && d[doseLow].start < p.date.addingTimeInterval(-7 * 3600) { doseLow += 1 }
            var recent: [AOInsulinDose] = []
            var k = doseLow
            while k < d.count && d[k].start <= p.date { recent.append(d[k]); k += 1 }
            guard AOInsulinModel.onBoard(recent, at: p.date) >= requiredIOB(p.date) else { continue }
            result.append(Episode(stretchStart: start, onset: p.date))
            counted = true
        }
        return result
    }

    enum Outcome: Equatable {
        case estimate(Double)
        /// A meal around it explains the high.
        case nearMeal
        /// Not enough time (or readings) since to judge.
        case tooSoon
    }

    /// What happened after an episode, as an insulin-need estimate.
    func outcome(of episode: Episode, glucose: [AOGlucosePoint], meals: [Date]) -> Outcome {
        let onset = episode.onset
        if meals.contains(where: { $0 >= episode.stretchStart.addingTimeInterval(-3600) && $0 <= onset.addingTimeInterval(checkAfter) }) {
            return .nearMeal
        }
        let after = glucose.filter { $0.date > onset && $0.date <= onset.addingTimeInterval(lowWindow) }
        if after.contains(where: { $0.mgdl < 70 }) { return .estimate(lowEstimate) }
        guard let last = glucose.map(\.date).max(), last >= onset.addingTimeInterval(lowWindow) else { return .tooSoon }
        let target = onset.addingTimeInterval(checkAfter)
        guard let check = after.min(by: { abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target)) }),
              abs(check.date.timeIntervalSince(target)) <= 15 * 60 else { return .tooSoon }
        return .estimate(check.mgdl > thresholdMgdl ? stillHighEstimate : 1.0)
    }
}

// MARK: - Workout prep, time-of-day profile, stacking guard

struct AOWorkoutHabit: Codable, Equatable, Hashable {
    let weekend: Bool
    let minuteOfDay: Int
    let frequency: Double
}

struct AOWorkoutHabitLearner {
    var slotMinutes = 30
    var minFrequency = 0.35
    var minOccurrences = 4
    var calendar = Calendar.current

    func habits(workouts: [AOWorkout], start: Date, end: Date) -> [AOWorkoutHabit] {
        var dayCount: [Bool: Int] = [true: 0, false: 0]
        var day = calendar.startOfDay(for: start)
        while day < end {
            dayCount[calendar.isDateInWeekend(day), default: 0] += 1
            day = calendar.date(byAdding: .day, value: 1, to: day)!
        }
        var slotDays: [Bool: [Int: Set<Date>]] = [true: [:], false: [:]]
        for w in workouts where w.start >= start && w.start < end && w.duration >= 20 * 60 {
            let c = calendar.dateComponents([.hour, .minute], from: w.start)
            let slot = ((c.hour ?? 0) * 60 + (c.minute ?? 0)) / slotMinutes
            slotDays[calendar.isDateInWeekend(w.start), default: [:]][slot, default: []].insert(calendar.startOfDay(for: w.start))
        }
        var result: [AOWorkoutHabit] = []
        for weekend in [false, true] {
            let days = dayCount[weekend] ?? 0
            guard days > 0 else { continue }
            let slots = slotDays[weekend] ?? [:]
            var candidates: [(slot: Int, freq: Double)] = []
            for (slot, set) in slots {
                let merged = set.union(slots[slot - 1] ?? []).union(slots[slot + 1] ?? [])
                let freq = Double(merged.count) / Double(days)
                if merged.count >= minOccurrences && freq >= minFrequency { candidates.append((slot: slot, freq: freq)) }
            }
            candidates.sort { $0.freq > $1.freq }
            var kept: [(slot: Int, freq: Double)] = []
            for c in candidates where !kept.contains(where: { abs($0.slot - c.slot) <= 2 }) { kept.append(c) }
            result += kept.map { AOWorkoutHabit(weekend: weekend, minuteOfDay: $0.slot * slotMinutes, frequency: $0.freq) }
        }
        return result
    }

    /// 75 min before a usual workout time until 30 min after it, unless a workout already started.
    func prepActive(habits: [AOWorkoutHabit], workouts: [AOWorkout], now: Date) -> Bool {
        let weekend = calendar.isDateInWeekend(now)
        let dayStart = calendar.startOfDay(for: now)
        for h in habits where h.weekend == weekend {
            let slot = dayStart.addingTimeInterval(TimeInterval(h.minuteOfDay * 60))
            guard now >= slot.addingTimeInterval(-75 * 60), now <= slot.addingTimeInterval(30 * 60) else { continue }
            if !workouts.contains(where: { $0.start >= slot.addingTimeInterval(-120 * 60) && $0.start <= now }) { return true }
        }
        return false
    }
}

/// Outcome-based time-of-day profile, learned from glucose only (no carbs, no insulin model).
/// Each day: for any hour with lows more than 4% of the time, the 1–2 hours *before* it get 2% less
/// insulin; hours with highs over 20% and almost no lows get 1.5% more. Bounded, and it settles
/// once outcomes improve, because it only looks at the last 7 days.
struct AOTimeOfDayProfile: Codable, Equatable {
    var factors: [Int: Double] = [:]
    var updatedAt: Date = .distantPast

    var stepDown = 0.02
    var stepUp = 0.015
    var lowThreshold = 0.04
    var highThreshold = 0.20
    var range: ClosedRange<Double> = 0.7...1.15

    func factor(at date: Date, calendar: Calendar = .current) -> Double {
        let f = factors[calendar.component(.hour, from: date)] ?? 1.0
        return min(max(f, range.lowerBound), range.upperBound)
    }

    /// Step sizes and limits for a learning strength (they aren't stored, so set before use).
    mutating func apply(_ strength: AOConfig.LearningStrength) {
        stepDown = strength.todStepDown
        stepUp = strength.todStepUp
        range = strength.todRange
        highThreshold = strength.todHighThreshold
    }

    /// Night hours whose increases were learned while they couldn't be applied (the layer stopped
    /// with the phone locked), so they kept growing. They start over at 100%; reductions stay.
    mutating func resetNightIncreases() {
        for hour in [22, 23, 0, 1, 2, 3, 4, 5, 6, 7] where (factors[hour] ?? 1.0) > 1.0 { factors[hour] = nil }
    }

    /// One step a day: "Learn now" more often than that would count the same week of readings twice.
    func isDue(now: Date) -> Bool { now.timeIntervalSince(updatedAt) >= 20 * 3600 }

    mutating func update(glucose: [AOGlucosePoint], now: Date, calendar: Calendar = .current) {
        var byHour: [Int: [Double]] = [:]
        for p in glucose where p.date >= now.addingTimeInterval(-7 * 24 * 3600) && p.date < now {
            byHour[calendar.component(.hour, from: p.date), default: []].append(p.mgdl)
        }
        for (hour, values) in byHour where values.count >= 36 {
            let low = Double(values.filter { $0 < 70 }.count) / Double(values.count)
            let high = Double(values.filter { $0 > 180 }.count) / Double(values.count)
            for lead in [1, 2] {
                let k = (hour - lead + 24) % 24
                let current = factors[k] ?? 1.0
                if low > lowThreshold {
                    factors[k] = max(range.lowerBound, current - stepDown)
                } else if high > highThreshold && low < lowThreshold / 2 {
                    factors[k] = min(range.upperBound, current + stepUp)
                }
            }
        }
        updatedAt = now
    }

    enum CodingKeys: String, CodingKey { case factors, updatedAt }
}

struct AOStackingGuard {
    var minIOB = 2.0
    var multipleOfTypical = 1.8
    var maxGlucose = 150.0
    var maxRiseMgdlPerMin = 0.5

    func active(iob: Double, typicalIOB: Double?, glucose: [AOGlucosePoint]) -> Bool {
        guard let typical = typicalIOB else { return false }
        let g = glucose.sorted { $0.date < $1.date }
        guard let latest = g.last, latest.mgdl < maxGlucose else { return false }
        var rate = 0.0
        if let prev = g.dropLast().last(where: { latest.date.timeIntervalSince($0.date) >= 9 * 60 }) {
            rate = (latest.mgdl - prev.mgdl) / (latest.date.timeIntervalSince(prev.date) / 60)
        }
        return iob > max(minIOB, multipleOfTypical * typical) && rate <= maxRiseMgdlPerMin
    }
}

extension AOInsulinModel {
    /// Total insulin on board (all delivered insulin, including basal) at `date`.
    static func onBoard(_ doses: [AOInsulinDose], at date: Date) -> Double {
        doses.reduce(0.0) { total, d in
            guard d.start <= date else { return total }
            let mid = d.start.addingTimeInterval(d.end.timeIntervalSince(d.start) / 2)
            return total + d.units * onBoardFraction(after: date.timeIntervalSince(mid))
        }
    }
}

// MARK: - Activity guard for automatic boluses (shared with LoopDataManager)

/// How much of an automatic bolus (Loop's automatic bolus or OpenAPS's SMB) may be given right now.
final class AOActivityGuard {
    static let shared = AOActivityGuard()
    private let lock = NSLock()
    private var factor: Double = 1
    private var reason: String?
    private var updatedAt: Date = .distantPast

    func set(factor: Double, reason: String?, at date: Date) {
        lock.lock(); self.factor = factor; self.reason = reason; updatedAt = date; lock.unlock()
    }

    /// Stale values (layer not running) mean no damping.
    func automaticBolusFactor(at date: Date) -> (factor: Double, reason: String?) {
        lock.lock(); defer { lock.unlock() }
        guard date.timeIntervalSince(updatedAt) < 10 * 60 else { return (1, nil) }
        return (factor, reason)
    }

    /// 0 during a ride/run or its prep window, `postFactor` for `postWindow` after it ends, else 1.
    static func factor(now: Date, workouts: [AOWorkout], prepActive: Bool, postFactor: Double,
                       postWindow: TimeInterval) -> (Double, String?) {
        if prepActive { return (0, "Ride or workout expected") }
        if workouts.contains(where: { $0.start <= now && $0.end >= now.addingTimeInterval(-5 * 60) && $0.duration >= 10 * 60 }) {
            return (0, "Riding / exercising")
        }
        if workouts.contains(where: { $0.end < now && now.timeIntervalSince($0.end) < postWindow && $0.duration >= 15 * 60 }) {
            return (postFactor, "After exercise")
        }
        return (1, nil)
    }
}

// MARK: - Claude estimate (pure parts: prompt, answer, caching)

/// Every 5 minutes (once per new CGM reading) Claude is sent a summary of the last hours and
/// answers with an insulin-needs percentage and a one-line reason. That percentage replaces the
/// learned patterns (signal factors, time-of-day profile, quiet day, recent sensitivity) and then
/// goes through the same decision engine as before: your limits, no increase when low or falling
/// or with a suspected site problem, 5% steps, never over your own overrides. Ride/workout
/// reductions and automatic-bolus damping still apply on their own. If Claude can't be reached,
/// answers late or answers something unusable, there is no Claude factor and Loop drifts back
/// to your normal settings. Claude never chooses a dose.
enum AOClaude {
    static let models: [(id: String, name: String)] = [
        ("claude-sonnet-5-5", "Sonnet"), ("claude-haiku-5-5", "Haiku"), ("claude-opus-5-5", "Opus"),
    ]
    static let defaultModel = "claude-sonnet-5-5"
    /// An answer is used for at most this long (normally replaced at the next reading).
    static let answerLifetime: TimeInterval = 11 * 60
    static let reasonMaxLength = 140

    struct Answer: Codable, Equatable {
        let scale: Double
        let reason: String
        let model: String
        /// When it was asked, and the CGM reading it was asked about.
        let askedAt: Date
        let glucoseDate: Date
    }

    /// A summary of the last hours, in mg/dL and units.
    struct Snapshot {
        var now: Date
        var glucose: [AOGlucosePoint]
        var doses: [AOInsulinDose]
        var carbs: [AOCarbEntry]
        var insulinOnBoard: Double
        var typicalInsulinOnBoard: Double?
        var isf: Double?
        var basal: Double?
        var target: ClosedRange<Double>?
        var range: ClosedRange<Double>
        var currentScale: Double
        var activeSignals: [String]
        var otherAdjustments: [String]
        var dayForecast: String?
        var siteAgeHours: Double?
        var siteFailureSuspected: Bool
        var deepReductionMinutes: Double = 0
        var stepsLast2h: Double?
        var lastNight: String?
        /// Loop's own predicted glucose (mg/dL) from its latest run, which already counts insulin
        /// on board and logged carbs. Empty when there isn't a fresh one.
        var forecast: [AOGlucosePoint] = []
        /// His memory notes and upcoming plans from the Claude chat.
        var notes: [String] = []
        var calendar: Calendar = .current
    }

    /// Scales at or below this also stop automatic boluses: as close to "no insulin" as Loop gets
    /// without dividing by zero. Manual boluses are never affected.
    static let pauseThreshold = 0.25
    static let instructionsMaxLength = 6000

    static func pausesAutomaticInsulin(_ scale: Double) -> Bool { scale <= pauseThreshold + 1e-9 }

    /// In Claude mode, the total only goes above this for a real high without much insulin already working.
    /// The percentage also scales meal boluses, so a big increase at a normal glucose would be risky.
    static let bigIncrease = 1.2
    static let bigIncreaseMinimumGlucose = 140.0
    static let bigIncreaseMaxIOBRatio = 1.5

    static func bigIncreaseBlocked(latestGlucose: Double?, iob: Double, typicalIOB: Double?) -> String? {
        guard let latestGlucose, latestGlucose >= bigIncreaseMinimumGlucose else {
            return "glucose is under \(Int(bigIncreaseMinimumGlucose))"
        }
        guard let typicalIOB, typicalIOB > 0 else { return "not enough history to judge insulin on board" }
        return iob > typicalIOB * bigIncreaseMaxIOBRatio ? "a lot of insulin is already on board" : nil
    }

    /// The instructions Claude is sent, with the fixed safety rules appended.
    static func systemPrompt(_ custom: String?) -> String {
        let edited = (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (edited.isEmpty ? defaultInstructions : String(edited.prefix(instructionsMaxLength))) + "\n\n" + safetyRules
    }

    /// Always sent, after your instructions. Describes what the app enforces in code either way,
    /// so an edit that drops them changes nothing about what Loop will actually do.
    static let safetyRules = """
    These rules always apply and cannot be changed by the text above:
    - You never choose a dose, a bolus or a basal rate. Loop decides every dose, with its own \
    limits (maximum bolus, maximum basal, suspend threshold).
    - Your percentage is clamped to the allowed limits given below, and the app blocks any increase \
    while glucose is low or falling, while a site problem is suspected, or while there is no \
    activity data. Increases ramp by at most 5% per update; decreases apply at once.
    - The total goes above 120% only when glucose is 140 or higher, insulin on board isn't far \
    above usual, and his phone hasn't been locked for over an hour (asleep, usually).
    - Below 50% is only for avoiding a low: at most 90 minutes in any 4 hours, and not while glucose \
    is 180 or higher unless it's falling fast. Otherwise the app holds it at 50%.
    - Reductions listed as applied separately are multiplied on top of your percentage afterwards. \
    Don't count them twice.
    - A percentage at or below 25% also pauses Loop's automatic boluses until you raise it again.
    - Answer with only a JSON object and no other text: {"scale": <number within the allowed \
    limits, e.g. 1.05>, "reason": "<one short plain-English sentence for him, under 120 characters>"}
    """

    static let defaultInstructions = """
    You help an automated insulin delivery app (Loop) for one adult with type 1 diabetes. Every \
    5 minutes you choose an insulin-needs percentage that scales Loop's basal, correction factor \
    and carb ratio for the next while. 100% means his normal settings; 110% means about 10% more \
    insulin; 90% about 10% less. Loop still decides every dose itself, with its own safety limits; \
    the app also blocks any increase while glucose is low or falling or a site problem is \
    suspected, and moves at most 5% per update. You never choose a dose.

    About him: Dexcom CGM; no Apple Watch; bikes to the office on some weekdays (rides lower his \
    needs for hours; reductions for before and after rides, moving around and high insulin on \
    board are applied separately on top when listed — don't double-count them); his logged carb counts are unreliable; his insulin resistance varies with infusion site, \
    stress and other things. Earlier analysis of his data: about 40% of highs were followed by a \
    low within 5 hours, and corrections given above 180 mg/dL were followed by a low within 4 hours \
    about half the time, usually because insulin already on board landed late. His priority is \
    fewer highs without more lows.

    How to decide: look at the glucose trend and how much insulin is already on board compared with \
    usual. Prefer 100% when unsure. Go above 100% only for a clear, sustained resistance pattern \
    (high and flat or rising for a long time despite at least usual insulin on board, no recent \
    carbs explaining it) and never when a lot of insulin on board is likely still to act. Go below \
    100% when lows are likely (falling toward range with insulin on board, after exercise, at night \
    after a correction). Move decisively when the picture is clear, and stay close to the current \
    percentage when it isn't.

    Loop's own forecast, when given, already counts the insulin on board. If it shows glucose \
    coming back into range or going below it within the next few hours, don't raise the \
    percentage: that insulin is about to land, and adding more is how corrections turn into lows. \
    If it stays well above range for hours despite usual insulin on board, that supports a \
    modest increase. It is a rough guide (it can't see unlogged food or activity), so weigh it \
    with the recent trend.

    The limits below are his settings. When they allow it, use the whole range: go low (or to the \
    very bottom, which pauses automatic insulin) when a low looks likely, and well above 100% for a \
    clear sustained high. A percentage near the bottom is a strong action — use it when it's \
    warranted, not as a habit, and raise it again once the risk has passed.
    """

    static func userPrompt(_ s: Snapshot) -> String {
        let f = DateFormatter()
        f.calendar = s.calendar
        f.timeZone = s.calendar.timeZone
        // Fixed 24-hour times whatever the phone's 12/24-hour setting (which otherwise overrides "HH").
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        func n(_ x: Double, _ digits: Int = 1) -> String { String(format: "%.\(digits)f", x) }
        var lines: [String] = []
        lines.append("Now: \(f.string(from: s.now)) (\(s.calendar.weekdaySymbols[s.calendar.component(.weekday, from: s.now) - 1])).")
        lines.append("Allowed limits: \(n(s.range.lowerBound, 2)) to \(n(s.range.upperBound, 2)). Current: \(n(s.currentScale, 2)).")
        if let t = s.target { lines.append("Target range: \(Int(t.lowerBound))–\(Int(t.upperBound)) mg/dL.") }
        if let isf = s.isf { lines.append("Correction factor now: 1 U lowers about \(Int(isf)) mg/dL.") }
        if let b = s.basal { lines.append("Scheduled basal now: \(n(b, 2)) U/h.") }
        var iob = "Insulin on board (all insulin incl. basal, model estimate): \(n(s.insulinOnBoard)) U"
        if let typical = s.typicalInsulinOnBoard { iob += "; usual at this hour: \(n(typical)) U" }
        lines.append(iob + ".")

        let g = s.glucose.filter { $0.date <= s.now }.sorted { $0.date < $1.date }
        let recent = g.filter { $0.date > s.now.addingTimeInterval(-3 * 3600) }
        if recent.isEmpty {
            lines.append("No CGM readings in the last 3 hours.")
        } else {
            lines.append("CGM, last 3 h (time mg/dL): " + recent.map { "\(f.string(from: $0.date)) \(Int($0.mgdl.rounded()))" }.joined(separator: ", "))
        }
        var hourly: [String] = []
        var hourStart = s.now.addingTimeInterval(-24 * 3600)
        while hourStart < s.now.addingTimeInterval(-3 * 3600) {
            let end = hourStart.addingTimeInterval(3600)
            let v = g.filter { $0.date >= hourStart && $0.date < end }.map(\.mgdl)
            if !v.isEmpty {
                hourly.append("\(f.string(from: hourStart)) \(Int(v.min()!.rounded()))–\(Int(v.max()!.rounded()))")
            }
            hourStart = end
        }
        if !hourly.isEmpty { lines.append("CGM earlier, hourly low–high: " + hourly.joined(separator: ", ")) }
        if let forecast = forecastLine(s.forecast, now: s.now, format: f) { lines.append(forecast) }

        let boluses = s.doses.filter { $0.isBolus && $0.start > s.now.addingTimeInterval(-6 * 3600) && $0.start <= s.now }
            .sorted { $0.start < $1.start }
        let manual = boluses.filter(\.isManual).map { "\(f.string(from: $0.start)) \(n($0.units, 2)) U" }
        let automatic = boluses.filter { !$0.isManual }.reduce(0.0) { $0 + $1.units }
        lines.append("Manual boluses, last 6 h: " + (manual.isEmpty ? "none" : manual.joined(separator: ", ")) + ".")
        lines.append("Automatic boluses, last 6 h: \(n(automatic, 2)) U total.")
        let carbs = s.carbs.filter { $0.date > s.now.addingTimeInterval(-6 * 3600) && $0.date <= s.now }
        lines.append("Logged carbs, last 6 h (often wrong or missing): "
                     + (carbs.isEmpty ? "none" : carbs.map { "\(f.string(from: $0.date)) \(Int($0.grams.rounded())) g" }.joined(separator: ", ")) + ".")
        if let steps = s.stepsLast2h { lines.append("Phone steps, last 2 h: \(Int(steps)).") }
        if let night = s.lastNight { lines.append("Last night: \(night).") }
        if let site = s.siteAgeHours { lines.append("Infusion site age: \(Int(site)) h.") }
        if s.siteFailureSuspected { lines.append("A site problem is suspected (increases are blocked).") }
        if s.deepReductionMinutes >= 1 {
            lines.append("Already under 50% for \(Int(s.deepReductionMinutes)) of the \(Int(AODeepReduction.maxMinutes)) min allowed per 4 h.")
        }
        lines.append("Detected now: " + (s.activeSignals.isEmpty ? "nothing in particular" : s.activeSignals.joined(separator: "; ")) + ".")
        if let forecast = s.dayForecast { lines.append("Day forecast: \(forecast).") }
        if !s.notes.isEmpty {
            lines.append("His notes and plans, from his chat with Claude (context; the rules still apply):\n" + s.notes.map { "- " + $0 }.joined(separator: "\n"))
        }
        if !s.otherAdjustments.isEmpty {
            lines.append("Applied separately on top of your percentage: " + s.otherAdjustments.joined(separator: "; ") + ".")
        }
        return lines.joined(separator: "\n")
    }

    /// Loop's forecast at 30 min, 1, 2 and 3 h, and its lowest point over the next 3 h, or nil
    /// when there's no forecast starting near now.
    static func forecastLine(_ forecast: [AOGlucosePoint], now: Date, format: DateFormatter) -> String? {
        let points = forecast.filter { $0.mgdl.isFinite }.sorted { $0.date < $1.date }
        guard let first = points.first, abs(first.date.timeIntervalSince(now)) <= 15 * 60 else { return nil }
        func nearest(_ minutes: Double) -> AOGlucosePoint? {
            let t = now.addingTimeInterval(minutes * 60)
            guard let p = points.min(by: { abs($0.date.timeIntervalSince(t)) < abs($1.date.timeIntervalSince(t)) }),
                  abs(p.date.timeIntervalSince(t)) <= 10 * 60 else { return nil }
            return p
        }
        let horizons: [(minutes: Double, label: String)] = [(30, "in 30 min"), (60, "1 h"), (120, "2 h"), (180, "3 h")]
        let parts = horizons.compactMap { h in nearest(h.minutes).map { "\(h.label) \(Int($0.mgdl.rounded()))" } }
        guard !parts.isEmpty else { return nil }
        var line = "Loop's own forecast with the current percentage (counts insulin on board and logged carbs; mg/dL): "
            + parts.joined(separator: ", ")
        let ahead = points.filter { $0.date > now && $0.date <= now.addingTimeInterval(3 * 3600) }
        if let lowest = ahead.min(by: { $0.mgdl < $1.mgdl }) {
            line += "; lowest \(Int(lowest.mgdl.rounded())) at \(format.string(from: lowest.date))"
        }
        return line + "."
    }

    /// The scale and reason from Claude's reply, or nil if it isn't usable. The scale is clamped
    /// to `range`; anything that isn't a finite number between 0 and 3 is rejected outright
    /// (0 is allowed and means "as little as possible", which clamps to your lowest setting).
    static func parse(_ text: String, range: ClosedRange<Double>) -> (scale: Double, reason: String)? {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
              let data = String(text[open...close]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let scale: Double
        if let number = object["scale"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            scale = number.doubleValue
        } else if let string = object["scale"] as? String, let value = Double(string) {
            scale = value
        } else {
            return nil
        }
        guard scale.isFinite, scale >= 0, scale <= 3 else { return nil }
        var reason = (object["reason"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        reason = reason.replacingOccurrences(of: "\n", with: " ")
        if reason.count > reasonMaxLength { reason = String(reason.prefix(reasonMaxLength - 1)) + "…" }
        if reason.isEmpty { reason = "No reason given" }
        let clamped = min(max(scale, range.lowerBound), range.upperBound)
        return ((clamped * 100).rounded() / 100, reason)
    }

    /// Ask again only for a new CGM reading (or when the last answer is too old to use).
    static func needsCall(cached: Answer?, latestGlucose: Date?, model: String, now: Date) -> Bool {
        guard let latest = latestGlucose else { return false }
        guard let cached, cached.model == model, now.timeIntervalSince(cached.askedAt) < answerLifetime else { return true }
        return latest > cached.glucoseDate
    }

    /// The cached answer if it's still fresh enough to use.
    static func usable(_ answer: Answer?, now: Date) -> Answer? {
        guard let answer, now.timeIntervalSince(answer.askedAt) < answerLifetime, now >= answer.askedAt else { return nil }
        return answer
    }

    /// Request body for the Messages API.
    ///
    /// Current models reason before they answer, and that counts toward `max_tokens`: with the old
    /// limit of 300 the reasoning could use all of it and leave no answer. Low effort keeps it short.
    /// The instructions are cached for an hour, since a 5-minute cache lapses between 5-minute calls.
    static func requestBody(model: String, user: String, instructions: String? = nil) -> Data? {
        let cache: [String: Any] = ["type": "ephemeral", "ttl": "1h"]
        let system: [String: Any] = ["type": "text", "text": systemPrompt(instructions), "cache_control": cache]
        let message: [String: Any] = ["role": "user", "content": user]
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 3000,
            "output_config": ["effort": "low"],
            "system": [system],
            "messages": [message],
        ]
        return try? JSONSerialization.data(withJSONObject: body)
    }

    /// The text of a Messages API reply, or the API's error message.
    static func replyText(_ data: Data) -> (text: String?, error: String?) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, "Unreadable reply") }
        if let error = object["error"] as? [String: Any] {
            return (nil, (error["message"] as? String) ?? "API error")
        }
        let blocks = object["content"] as? [[String: Any]] ?? []
        let text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined()
        if text.isEmpty { return (nil, object["stop_reason"] as? String == "max_tokens" ? "Ran out of room before answering" : "Empty reply") }
        return (text, nil)
    }

    /// Claude's own range: your lowest/highest settings (not widened by learning strength).
    static func range(_ c: AOConfig) -> ClosedRange<Double> {
        let lo = min(max(c.minScale, AOConfig.absoluteMinScale), 1.0)
        let hi = max(min(c.maxScale, AOConfig.absoluteMaxScale), 1.0)
        return lo...hi
    }

    /// Reductions that keep applying on top of Claude's percentage, because they protect against
    /// lows: before a ride, high insulin on board (stacking guard). Only when they reduce insulin.
    static let keptExtraReasons: Set<String> = ["Workout soon", "Ride home likely", "High insulin on board"]

    static func keptExtras(_ extras: [(reason: String, factor: Double)]) -> [(reason: String, factor: Double)] {
        extras.filter { keptExtraReasons.contains($0.reason) && $0.factor < 1.0 }
    }

    /// Detected signals that keep applying on top of Claude's percentage: the ones with a
    /// reduce-only starting point (after exercise, moving around, alcohol), and only while what
    /// was learned for them still reduces insulin. Everything else is left to Claude.
    static func keptSignals(_ active: Set<AOSignal>, factors: AOLearnedFactors) -> Set<AOSignal> {
        active.filter { AOPatternLearner.priors[$0] != nil && factors.factor(for: $0) < 1.0 }
    }
}
