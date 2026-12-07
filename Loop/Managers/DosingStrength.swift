//
//  DosingStrength.swift
//  Loop
//
//  One control for how firmly the automatic algorithm corrects, instead of a dozen knobs.
//  A level (1 Gentle … 5 Strong) sets every aggressiveness setting for whichever algorithm is
//  running (Loop or OpenAPS). Auto-tune moves the level from your own lows and highs, one step
//  at a time. Your therapy settings (basal, ISF, carb ratio, targets, max basal, max bolus) are
//  never changed, and Loop's limits always apply.
//
//  Simulated levels and the auto-tune rule: AdaptiveAdjustmentsValidation/strength.py (README, round 6).
//

import Foundation
import HealthKit
import LoopKit
import LoopCore
import UserNotifications

enum DosingStrength {
    static let levels = 1...5
    static let defaultLevel = 3

    static func title(_ level: Int) -> String {
        switch level {
        case 1: return "Gentle"
        case 2: return "Easy"
        case 3: return "Balanced"
        case 4: return "Firm"
        default: return "Strong"
        }
    }

    static func summary(_ level: Int) -> String {
        switch level {
        case 1: return "Slow, small corrections. Fewest lows, more time high."
        case 2: return "Careful corrections."
        case 3: return "Middle ground. A good starting point."
        case 4: return "Brings highs down faster."
        default: return "Fastest at bringing highs down. More chance of lows."
        }
    }

    // MARK: Loop

    /// Share of the needed correction Loop gives as an automatic bolus each cycle: near the
    /// bottom of your correction range, and at 200 mg/dL and above (scaled linearly between,
    /// like Glucose Based Partial Application).
    static func loopPartialApplication(_ level: Int) -> (nearTarget: Double, at200: Double) {
        switch clamp(level) {
        case 1: return (0.15, 0.30)
        case 2: return (0.20, 0.45)
        case 3: return (0.25, 0.60)
        case 4: return (0.30, 0.75)
        default: return (0.35, 0.90)
        }
    }

    static func loopApplicationFactor(level: Int, glucoseMgdl: Double, correctionLowerBound: Double) -> Double {
        let (lo, hi) = loopPartialApplication(level)
        let start = correctionLowerBound + 10
        guard 200 > start else { return hi }
        let fraction = min(max((glucoseMgdl - start) / (200 - start), 0), 1)
        return lo + (hi - lo) * fraction
    }

    // MARK: OpenAPS

    struct Oref: Equatable {
        let enableSMB: Bool
        let enableUAM: Bool
        let smbDeliveryRatio: Double
        let maxSMBBasalMinutes: Double
        let dynamicISF: Bool
        let adjustmentFactor: Double
        let bolusFraction: Double
    }

    static func oref(_ level: Int) -> Oref {
        switch clamp(level) {
        case 1: return Oref(enableSMB: false, enableUAM: false, smbDeliveryRatio: 0.5, maxSMBBasalMinutes: 30, dynamicISF: false, adjustmentFactor: 0.8, bolusFraction: 0.7)
        case 2: return Oref(enableSMB: true, enableUAM: false, smbDeliveryRatio: 0.4, maxSMBBasalMinutes: 30, dynamicISF: false, adjustmentFactor: 0.8, bolusFraction: 0.75)
        case 3: return Oref(enableSMB: true, enableUAM: true, smbDeliveryRatio: 0.5, maxSMBBasalMinutes: 30, dynamicISF: false, adjustmentFactor: 0.8, bolusFraction: 0.8)
        case 4: return Oref(enableSMB: true, enableUAM: true, smbDeliveryRatio: 0.6, maxSMBBasalMinutes: 60, dynamicISF: true, adjustmentFactor: 0.8, bolusFraction: 0.85)
        default: return Oref(enableSMB: true, enableUAM: true, smbDeliveryRatio: 0.7, maxSMBBasalMinutes: 90, dynamicISF: true, adjustmentFactor: 1.0, bolusFraction: 0.9)
        }
    }

    static func apply(_ level: Int, to s: inout OrefDosingSettings) {
        let o = oref(level)
        s.enableSMB = o.enableSMB
        s.enableUAM = o.enableUAM
        s.smbDeliveryRatio = o.smbDeliveryRatio
        s.maxSMBBasalMinutes = o.maxSMBBasalMinutes
        s.dynamicISF = o.dynamicISF
        s.adjustmentFactor = o.adjustmentFactor
        s.bolusFraction = o.bolusFraction
    }

    /// The OpenAPS settings a level owns, read back from stored settings (to spot hand edits).
    static func orefOwned(_ s: OrefDosingSettings) -> Oref {
        Oref(enableSMB: s.enableSMB, enableUAM: s.enableUAM, smbDeliveryRatio: s.smbDeliveryRatio,
             maxSMBBasalMinutes: s.maxSMBBasalMinutes, dynamicISF: s.dynamicISF,
             adjustmentFactor: s.adjustmentFactor, bolusFraction: s.bolusFraction)
    }

    /// The level closest to hand-set OpenAPS settings (ties go to the gentler level). Used once,
    /// when this feature first starts, so turning it on doesn't jump to a very different setup.
    static func closestLevel(to s: OrefDosingSettings) -> Int {
        func distance(_ o: Oref) -> Double {
            var d = 0.0
            if o.enableSMB != s.enableSMB { d += 3 }
            if o.enableUAM != (s.enableUAM && s.enableSMB) { d += 2 }
            if o.dynamicISF != s.dynamicISF { d += 2 }
            d += abs(o.maxSMBBasalMinutes - s.maxSMBBasalMinutes) / 30
            d += abs(o.smbDeliveryRatio - s.smbDeliveryRatio) * 5
            return d
        }
        return levels.min { distance(oref($0)) < distance(oref($1)) } ?? defaultLevel
    }

    static func clamp(_ level: Int) -> Int { min(max(level, levels.lowerBound), levels.upperBound) }
}

/// Loop's automatic-bolus share, set by the dosing strength level.
struct DosingStrengthApplicationFactorStrategy: ApplicationFactorStrategy {
    let level: Int

    func calculateDosingFactor(for glucose: HKQuantity, correctionRangeSchedule: GlucoseRangeSchedule, settings: LoopSettings) -> Double {
        let lower = correctionRangeSchedule.quantityRange(at: Date()).lowerBound.doubleValue(for: .milligramsPerDeciliter)
        return DosingStrength.loopApplicationFactor(level: level, glucoseMgdl: glucose.doubleValue(for: .milligramsPerDeciliter),
                                                    correctionLowerBound: lower)
    }
}

// MARK: - Stored state

struct DosingStrengthChange: Codable, Equatable, Identifiable {
    var id: Date { date }
    let date: Date
    let from: Int
    let to: Int
    let reason: String
    let automatic: Bool
}

/// One day's glucose outcome and the level that was in use.
struct DosingStrengthDay: Codable, Equatable {
    let day: Date
    let level: Int
    let inRange: Double
    let low: Double
    let veryLow: Double
    let high: Double
}

struct DosingStrengthSettings: Codable, Equatable {
    /// false = "Custom": the person changed one of the underlying settings by hand, so the
    /// level and auto-tune leave everything alone until they go back to a level.
    var managed = true
    var level = DosingStrength.defaultLevel
    var autoTune = true
    var lastChange: Date?
    var lastStepDown: Date?
    var lastRun: Date?
    /// Newest first.
    var changes: [DosingStrengthChange] = []
    /// Oldest first.
    var days: [DosingStrengthDay] = []

    var isManaged: Bool { managed }

    private static let key = "com.loopkit.Loop.DosingStrength.settings"

    static var current: DosingStrengthSettings {
        get {
            if let data = UserDefaults.appGroup?.data(forKey: key),
               let s = try? JSONDecoder().decode(DosingStrengthSettings.self, from: data) {
                return s
            }
            // First start, and keep it: with OpenAPS dosing, the level nearest the hand-set OpenAPS
            // settings; with Loop, Balanced (close to Loop's standard 40% automatic bolus).
            var s = DosingStrengthSettings()
            let oref = OrefDosingSettings.stored
            s.level = oref.mode == .active ? DosingStrength.closestLevel(to: oref) : DosingStrength.defaultLevel
            UserDefaults.appGroup?.set(try? JSONEncoder().encode(s), forKey: key)
            return s
        }
        set {
            UserDefaults.appGroup?.set(try? JSONEncoder().encode(newValue), forKey: key)
            DispatchQueue.main.async { NotificationCenter.default.post(name: .dosingStrengthDidChange, object: nil) }
        }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DosingStrengthSettings()
        managed = try c.decodeIfPresent(Bool.self, forKey: .managed) ?? d.managed
        level = DosingStrength.clamp(try c.decodeIfPresent(Int.self, forKey: .level) ?? d.level)
        autoTune = try c.decodeIfPresent(Bool.self, forKey: .autoTune) ?? d.autoTune
        lastChange = try c.decodeIfPresent(Date.self, forKey: .lastChange)
        lastStepDown = try c.decodeIfPresent(Date.self, forKey: .lastStepDown)
        lastRun = try c.decodeIfPresent(Date.self, forKey: .lastRun)
        changes = try c.decodeIfPresent([DosingStrengthChange].self, forKey: .changes) ?? []
        days = try c.decodeIfPresent([DosingStrengthDay].self, forKey: .days) ?? []
    }

    mutating func setLevel(_ newLevel: Int, reason: String, automatic: Bool, at date: Date = Date()) {
        let to = DosingStrength.clamp(newLevel)
        let from = level
        managed = true
        guard to != from else { return }
        level = to
        lastChange = date
        if to < from { lastStepDown = date }
        changes.insert(DosingStrengthChange(date: date, from: from, to: to, reason: reason, automatic: automatic), at: 0)
        if changes.count > 40 { changes.removeLast(changes.count - 40) }
    }

    /// Average outcome per level over the stored days.
    func outcomes() -> [Int: (days: Int, inRange: Double, low: Double, high: Double)] {
        var out: [Int: (days: Int, inRange: Double, low: Double, high: Double)] = [:]
        for l in DosingStrength.levels {
            let ds = days.filter { $0.level == l }
            guard !ds.isEmpty else { continue }
            let n = Double(ds.count)
            out[l] = (ds.count, ds.map(\.inRange).reduce(0, +) / n, ds.map(\.low).reduce(0, +) / n, ds.map(\.high).reduce(0, +) / n)
        }
        return out
    }
}

extension Notification.Name {
    static let dosingStrengthDidChange = Notification.Name("com.loopkit.Loop.DosingStrength.didChange")
}

// MARK: - Auto-tune

/// Once a day, highs first: one step up when highs persist (over 8% of 3 days above 180) while
/// lows stay under 4% and there were no severe lows; one step down only for heavy lows (over 6%
/// of 3 days below 70, or over 1% below 54, the consensus limit for severe lows). For ordinary lows
/// auto-tune stops at Balanced; severe lows can take it lower. You can always pick a level yourself.
struct DosingStrengthTuner {
    struct Stats: Equatable {
        let inRange: Double
        let low: Double
        let veryLow: Double
        let high: Double
        let count: Int
    }

    var lowStepDown = 0.06
    var veryLowStepDown = 0.01
    var lowStepUp = 0.04
    var highStepUp = 0.08
    var holdDays = 2.0
    var holdAfterStepDownDays = 3.0
    /// Auto-tune's lowest level.
    var floor = DosingStrength.defaultLevel
    /// Needs this share of CGM readings in the window.
    var minCoverage = 0.7

    static func stats(_ glucose: [AOGlucosePoint], from start: Date, to end: Date) -> Stats? {
        let xs = glucose.filter { $0.date > start && $0.date <= end }.map(\.mgdl)
        guard !xs.isEmpty else { return nil }
        let n = Double(xs.count)
        return Stats(inRange: Double(xs.filter { $0 >= 70 && $0 <= 180 }.count) / n,
                     low: Double(xs.filter { $0 < 70 }.count) / n,
                     veryLow: Double(xs.filter { $0 < 54 }.count) / n,
                     high: Double(xs.filter { $0 > 180 }.count) / n,
                     count: xs.count)
    }

    private func covered(_ s: Stats?, days: Double) -> Stats? {
        guard let s, Double(s.count) >= days * 288 * minCoverage else { return nil }
        return s
    }

    /// The new level and why, or nil to stay.
    func decide(level: Int, lastChange: Date?, lastStepDown: Date?, glucose: [AOGlucosePoint], now: Date) -> (level: Int, reason: String)? {
        let day: TimeInterval = 24 * 3600
        guard let s3 = covered(Self.stats(glucose, from: now.addingTimeInterval(-3 * day), to: now), days: 3) else { return nil }
        let s7 = covered(Self.stats(glucose, from: now.addingTimeInterval(-7 * day), to: now), days: 7)
        let sinceChange = lastChange.map { now.timeIntervalSince($0) } ?? .infinity
        let sinceDown = lastStepDown.map { now.timeIntervalSince($0) } ?? .infinity

        if s3.low > lowStepDown || s3.veryLow > veryLowStepDown {
            // The Balanced floor holds for ordinary lows; severe lows can still go below it.
            let lowest = s3.veryLow > veryLowStepDown ? DosingStrength.levels.lowerBound : floor
            guard sinceChange >= 2 * day, level > lowest else { return nil }
            let why = s3.veryLow > veryLowStepDown
                ? "\(pct(s3.veryLow)) of the last 3 days below 54 mg/dL"
                : "\(pct(s3.low)) of the last 3 days below 70 mg/dL"
            return (level - 1, "Stepped down: \(why).")
        }
        if let s7, s3.high > highStepUp, s3.low < lowStepUp * 1.25, s7.low < lowStepUp, s3.veryLow < 0.005,
           sinceChange >= holdDays * day, sinceDown >= holdAfterStepDownDays * day,
           level < DosingStrength.levels.upperBound {
            return (level + 1, "Stepped up: \(pct(s3.high)) of the last 3 days above 180 mg/dL, lows \(pct(s7.low)) over 7 days.")
        }
        return nil
    }

    private func pct(_ x: Double) -> String {
        x < 0.1 ? String(format: "%.1f%%", x * 100) : "\(Int((x * 100).rounded()))%"
    }
}

/// Runs the tuner and records daily outcomes. Called from the adaptive manager's 5-minute update.
enum DosingStrengthAutoTune {
    static let runHour = 4

    static func runIfDue(now: Date, calendar: Calendar = .current,
                         glucose: (Date, Date) async throws -> [AOGlucosePoint]) async {
        var s = DosingStrengthSettings.current
        guard calendar.component(.hour, from: now) >= runHour else { return }
        if let last = s.lastRun, calendar.isDate(last, inSameDayAs: now) { return }
        let today = calendar.startOfDay(for: now)
        guard let samples = try? await glucose(today.addingTimeInterval(-8 * 24 * 3600), now) else { return }

        // Yesterday's outcome, with the level that was in use for it.
        let yesterday = today.addingTimeInterval(-24 * 3600)
        if s.days.last.map({ !calendar.isDate($0.day, inSameDayAs: yesterday) }) ?? true,
           let st = DosingStrengthTuner.stats(samples, from: yesterday, to: today), st.count >= 288 / 2 {
            s.days.append(DosingStrengthDay(day: yesterday, level: s.managed ? s.level : 0,
                                            inRange: st.inRange, low: st.low, veryLow: st.veryLow, high: st.high))
            if s.days.count > 90 { s.days.removeFirst(s.days.count - 90) }
        }
        s.lastRun = now

        var change: DosingStrengthChange?
        if s.managed && s.autoTune,
           let decision = DosingStrengthTuner().decide(level: s.level, lastChange: s.lastChange, lastStepDown: s.lastStepDown,
                                                       glucose: samples, now: now) {
            s.setLevel(decision.level, reason: decision.reason, automatic: true, at: now)
            change = s.changes.first
        }
        DosingStrengthSettings.current = s

        if let change {
            let content = UNMutableNotificationContent()
            content.title = "Dosing strength: \(DosingStrength.title(change.from)) → \(DosingStrength.title(change.to))"
            content.body = change.reason + " Change it any time in Settings › Dosing."
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "DosingStrength", content: content, trigger: nil))
        }
    }
}

// MARK: - What a level means, in your own numbers

struct DosingStrengthPreview {
    struct Inputs {
        let isf: Double          // mg/dL per U
        let targetLow: Double    // mg/dL
        let targetMid: Double    // mg/dL
        let basal: Double        // U/h
        let maxBolus: Double     // U
        let maxBasal: Double     // U/h
    }

    static let exampleGlucose = 200.0

    /// What each algorithm would start with at 200 mg/dL, nothing on board and steady.
    static func describe(level: Int, openAPS: Bool, inputs i: Inputs) -> String {
        let needed = max(0, (exampleGlucose - i.targetMid) / i.isf)
        if openAPS {
            let o = DosingStrength.oref(level)
            if !o.enableSMB {
                let rate = min(i.basal + 2 * needed, i.maxBasal)
                return String(format: "No automatic boluses. Raises basal to %.2f U/h and re-checks every 5 minutes.", rate)
            }
            let smb = min(needed * o.smbDeliveryRatio, i.basal * o.maxSMBBasalMinutes / 60, i.maxBolus)
            return String(format: "Gives %.2f U right away (of %.1f U needed), then more every 5 minutes if still high.", smb, needed)
        }
        let factor = DosingStrength.loopApplicationFactor(level: level, glucoseMgdl: exampleGlucose, correctionLowerBound: i.targetLow)
        let now = min(needed * factor, i.maxBolus)
        return String(format: "Gives %.2f U right away (of %.1f U needed), then more every 5 minutes if still high.", now, needed)
    }
}
