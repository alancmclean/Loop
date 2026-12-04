//
//  SnackNudge.swift
//  Loop
//
//  Snack Nudge: an extra, display-only line on the home-screen glucose chart that reads
//  higher than your real glucose, to make an unplanned snack feel less appealing.
//
//  Safety design (each point is covered by SnackNudgeTests):
//  - Display only. The nudge series is computed at draw time from the real samples and
//    handed to the status chart's alternate line. It is never stored, never written to
//    HealthKit, Nightscout or anywhere else, and never passed to any dosing code, Loop or OpenAPS.
//  - While the line shows, press-and-hold readouts on the glucose chart are off, so a nudge
//    value can never be read out as a number.
//  - Real data is never altered. The real glucose dots, the HUD, the Watch, widgets, the
//    bolus and carb screens and the prediction screen all keep showing real values.
//  - Lows are never misrepresented, and neither is anything heading toward one. The line
//    is hidden entirely unless ALL of these hold for the latest reading:
//      • reading is fresh (≤ 10 min old)
//      • real glucose ≥ 120 mg/dL
//      • not falling faster than 1 mg/dL/min over the last 15 min (trend must be known)
//      • Loop's own prediction stays ≥ 100 mg/dL for the next 60 min (prediction must exist)
//  - The offset fades to zero as real glucose approaches 120, so the two lines merge
//    rather than jump apart.
//
//  Behavioral design:
//  - A constant offset gets mentally subtracted within days. The maximum offset varies by
//    day (70–100% of the chosen strength), so "nudge minus X" is never a reliable trick,
//    while staying steady within a day so the line doesn't jitter.
//  - The offset scales with how high you really are, so it amplifies a real signal
//    ("you're already up") rather than inventing one when you're in range.
//  - It can be limited to the hours when unplanned snacking happens (e.g. evenings),
//    so it stays salient instead of becoming wallpaper.
//

import Foundation
import HealthKit
import LoopKit

extension Notification.Name {
    static let snackNudgeSettingsDidChange = Notification.Name("com.loopkit.Loop.SnackNudge.settingsDidChange")
}

struct SnackNudgeSettings: Codable, Equatable {
    enum Strength: String, Codable, CaseIterable {
        case gentle, medium, strong

        /// Largest offset in mg/dL, reached when real glucose is at or above `SnackNudge.fullEffectAt`.
        var maxOffset: Double {
            switch self {
            case .gentle: return 20
            case .medium: return 30
            case .strong: return 40
            }
        }
    }

    var enabled = false
    var strength: Strength = .medium
    /// Active hours, local time. 0 → 24 means all day. If `activeFromHour > activeToHour`
    /// the window wraps past midnight (e.g. 20 → 2 is 8pm to 2am).
    var activeFromHour = 0
    var activeToHour = 24

    private static let key = "com.loopkit.Loop.SnackNudge.settings"

    static var current: SnackNudgeSettings {
        get {
            guard let data = UserDefaults.appGroup?.data(forKey: key),
                  let s = try? JSONDecoder().decode(SnackNudgeSettings.self, from: data) else { return SnackNudgeSettings() }
            return s
        }
        set {
            UserDefaults.appGroup?.set(try? JSONEncoder().encode(newValue), forKey: key)
            NotificationCenter.default.post(name: .snackNudgeSettingsDidChange, object: nil)
        }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SnackNudgeSettings()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? d.enabled
        strength = try c.decodeIfPresent(Strength.self, forKey: .strength) ?? d.strength
        activeFromHour = try c.decodeIfPresent(Int.self, forKey: .activeFromHour) ?? d.activeFromHour
        activeToHour = try c.decodeIfPresent(Int.self, forKey: .activeToHour) ?? d.activeToHour
    }

    func isActive(at date: Date, calendar: Calendar) -> Bool {
        let from = max(0, min(23, activeFromHour))
        let to = max(1, min(24, activeToHour))
        if from == 0 && to == 24 { return true }
        let hour = calendar.component(.hour, from: date)
        if from < to { return hour >= from && hour < to }
        if from > to { return hour >= from || hour < to }
        return false
    }
}

struct SnackNudgePoint: Equatable {
    let date: Date
    let mgdl: Double
}

enum SnackNudge {
    /// Below this real value there is no nudge at all.
    static let protectedFloor = 120.0
    /// At or above this real value the full (daily) offset applies.
    static let fullEffectAt = 180.0
    /// Falling faster than this (mg/dL per minute) hides the nudge.
    static let maxFallRate = -1.0
    static let trendWindow: TimeInterval = .minutes(15)
    /// Loop's prediction must stay at or above this over `predictionHorizon`.
    static let minPredicted = 100.0
    static let predictionHorizon: TimeInterval = .minutes(60)
    static let maxDataAge: TimeInterval = .minutes(10)
    /// How far back the nudge line is drawn.
    static let lookback: TimeInterval = .hours(2)
    static let displayCeiling = 400.0

    enum Gate: Equatable {
        case off, outsideActiveHours, noData, staleData, belowFloor, trendUnknown, falling, noPrediction, predictedLow, active
    }

    struct Result: Equatable {
        let gate: Gate
        let series: [SnackNudgePoint]
        static func hidden(_ gate: Gate) -> Result { Result(gate: gate, series: []) }
    }

    /// 0.7–1.0, steady within a calendar day, different across days.
    static func dayFactor(for date: Date, calendar: Calendar) -> Double {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        var x = UInt64((c.year ?? 0) * 10_000 + (c.month ?? 0) * 100 + (c.day ?? 0))
        // SplitMix64 finalizer: deterministic, well-spread.
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        x ^= x >> 31
        return 0.7 + 0.3 * Double(x % 1000) / 999.0
    }

    static func offset(forReal mgdl: Double, maxOffset: Double) -> Double {
        let ramp = (mgdl - protectedFloor) / (fullEffectAt - protectedFloor)
        return max(0, min(1, ramp)) * maxOffset
    }

    /// Least-squares slope in mg/dL per minute over the trend window, or nil if not enough data.
    static func trend(_ glucose: [SnackNudgePoint], endingAt end: Date) -> Double? {
        let window = glucose.filter { $0.date > end.addingTimeInterval(-trendWindow) && $0.date <= end }
        guard window.count >= 2,
              let first = window.first?.date, let last = window.last?.date,
              last.timeIntervalSince(first) >= .minutes(5) else { return nil }
        let xs = window.map { $0.date.timeIntervalSince(first) / 60 }
        let ys = window.map { $0.mgdl }
        let n = Double(window.count)
        let mx = xs.reduce(0, +) / n, my = ys.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (x, y) in zip(xs, ys) { num += (x - mx) * (y - my); den += (x - mx) * (x - mx) }
        return den > 0 ? num / den : nil
    }

    static func evaluate(glucose unsorted: [SnackNudgePoint],
                         predicted: [SnackNudgePoint],
                         settings: SnackNudgeSettings,
                         now: Date,
                         calendar: Calendar) -> Result {
        guard settings.enabled else { return .hidden(.off) }
        guard settings.isActive(at: now, calendar: calendar) else { return .hidden(.outsideActiveHours) }

        let glucose = unsorted.filter { $0.date <= now }.sorted { $0.date < $1.date }
        guard let latest = glucose.last else { return .hidden(.noData) }
        guard now.timeIntervalSince(latest.date) <= maxDataAge else { return .hidden(.staleData) }
        guard latest.mgdl >= protectedFloor else { return .hidden(.belowFloor) }

        guard let slope = trend(glucose, endingAt: latest.date) else { return .hidden(.trendUnknown) }
        guard slope >= maxFallRate else { return .hidden(.falling) }

        let upcoming = predicted.filter { $0.date > now && $0.date <= now.addingTimeInterval(predictionHorizon) }
        guard let lowestPredicted = upcoming.map({ $0.mgdl }).min() else { return .hidden(.noPrediction) }
        guard lowestPredicted >= minPredicted else { return .hidden(.predictedLow) }

        let maxOffset = settings.strength.maxOffset * dayFactor(for: now, calendar: calendar)
        let start = latest.date.addingTimeInterval(-lookback)
        let series = glucose
            .filter { $0.date >= start }
            .map { p in
                SnackNudgePoint(date: p.date,
                                mgdl: min(displayCeiling, max(p.mgdl, p.mgdl + offset(forReal: p.mgdl, maxOffset: maxOffset))))
            }
        return Result(gate: .active, series: series)
    }
}

// MARK: - LoopKit adapter (display only)

extension SnackNudge {
    /// Returns values for the chart's alternate line only. Do not store these or pass them to dosing.
    static func chartValues(glucose: [GlucoseValue],
                            predicted: [GlucoseValue],
                            settings: SnackNudgeSettings = .current,
                            now: Date = Date(),
                            calendar: Calendar = .current) -> (gate: Gate, values: [GlucoseValue]) {
        let unit = HKUnit.milligramsPerDeciliter
        func points(_ values: [GlucoseValue]) -> [SnackNudgePoint] {
            values.map { SnackNudgePoint(date: $0.startDate, mgdl: $0.quantity.doubleValue(for: unit)) }
        }
        let result = evaluate(glucose: points(glucose), predicted: points(predicted),
                              settings: settings, now: now, calendar: calendar)
        let values: [GlucoseValue] = result.series.map {
            SimpleGlucoseValue(startDate: $0.date, quantity: HKQuantity(unit: unit, doubleValue: $0.mgdl)) as GlucoseValue
        }
        return (result.gate, values)
    }
}
