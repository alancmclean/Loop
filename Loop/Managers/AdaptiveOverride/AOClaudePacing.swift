//
//  AOClaudePacing.swift
//  Loop
//
//  When Claude mode asks Claude. There's no heartbeat: the phone looks at every CGM reading itself,
//  for free, and only asks when there's something to decide.
//
//   - Claude says how long its answer should stand. Until then the phone keeps using it.
//   - The phone breaks in early when something Claude couldn't have known happens: glucose isn't
//     where Loop expected, a new bolus, new activity, waking up.
//   - When glucose is in range and staying there, nobody is asked: insulin needs are 100%.
//   - Asleep, only a real reason counts, and it takes more to be one.
//
//  This only decides about asking. The guards (no increase while low or falling, limits, 5% steps,
//  site problems) run on the phone at every reading, whatever Claude said and however long ago.
//

import Foundation

/// The situation at one reading, as far as it matters for asking.
struct AOClaudeMoment: Codable, Equatable {
    var date: Date
    var glucose: Double
    /// mg/dL per minute over the last 15 minutes.
    var perMinute: Double?
    /// Loop's forecast every 15 minutes from `date`, up to 3 h (mg/dL).
    var course: [Double] = []
    /// Insulin on board compared with usual for this hour.
    var insulinRatio: Double?
    var lastManualBolus: Date?
    var signals: Set<String> = []
    var siteProblem = false
    var asleep = false

    static let courseStep: TimeInterval = 15 * 60

    init(date: Date, glucose: Double, perMinute: Double? = nil, course: [Double] = [], insulinRatio: Double? = nil,
         lastManualBolus: Date? = nil, signals: Set<String> = [], siteProblem: Bool = false, asleep: Bool = false) {
        self.date = date
        self.glucose = glucose
        self.perMinute = perMinute
        self.course = course
        self.insulinRatio = insulinRatio
        self.lastManualBolus = lastManualBolus
        self.signals = signals
        self.siteProblem = siteProblem
        self.asleep = asleep
    }

    /// From raw readings and Loop's forecast; nil without a reading.
    init?(now: Date, glucose: [AOGlucosePoint], forecast: [AOGlucosePoint], insulinOnBoard: Double, typicalInsulinOnBoard: Double?,
          lastManualBolus: Date?, signals: Set<String>, siteProblem: Bool, stepsLastHour: Double?, calendar: Calendar) {
        let sorted = glucose.filter { $0.date <= now }.sorted { $0.date < $1.date }
        guard let latest = sorted.last else { return nil }
        var rate: Double?
        if let before = sorted.last(where: { latest.date.timeIntervalSince($0.date) >= 13 * 60 }), latest.date.timeIntervalSince(before.date) <= 25 * 60 {
            rate = (latest.mgdl - before.mgdl) / (latest.date.timeIntervalSince(before.date) / 60)
        }
        var course: [Double] = []
        let ahead = forecast.filter { $0.mgdl.isFinite }.sorted { $0.date < $1.date }
        for i in 0...12 {
            let t = now.addingTimeInterval(Double(i) * Self.courseStep)
            guard let p = ahead.min(by: { abs($0.date.timeIntervalSince(t)) < abs($1.date.timeIntervalSince(t)) }), abs(p.date.timeIntervalSince(t)) <= 8 * 60 else { break }
            course.append(p.mgdl)
        }
        self.init(date: now, glucose: latest.mgdl, perMinute: rate, course: course,
                  insulinRatio: typicalInsulinOnBoard.flatMap { $0 > 0.3 ? insulinOnBoard / $0 : nil }, lastManualBolus: lastManualBolus, signals: signals,
                  siteProblem: siteProblem, asleep: Self.isAsleep(now, stepsLastHour: stepsLastHour, calendar: calendar))
    }

    /// 23:00 to 6:30 without moving about. Unknown steps count as not moving.
    static func isAsleep(_ now: Date, stepsLastHour: Double?, calendar: Calendar) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: now)
        let minutes = (c.hour ?? 12) * 60 + (c.minute ?? 0)
        return (minutes >= 23 * 60 || minutes < 6 * 60 + 30) && (stepsLastHour ?? 0) < 60
    }

    /// Where Loop thought glucose would be at `t`, when this moment was taken.
    func expected(at t: Date) -> Double? {
        let i = t.timeIntervalSince(date) / Self.courseStep
        guard i >= 0, !course.isEmpty, i <= Double(course.count - 1) else { return nil }
        let low = Int(i), high = min(low + 1, course.count - 1)
        return course[low] + (course[high] - course[low]) * (i - Double(low))
    }

    /// Lowest and highest over the next 2 hours.
    var forecastLow: Double? { course.prefix(9).min() }
    var forecastHigh: Double? { course.prefix(9).max() }
}

enum AOClaudePacer {
    enum Step: Equatable {
        case ask(String)
        /// Keep using the last answer.
        case hold
        /// In range and staying there: 100%, nobody asked.
        case steady
        /// There's a reason to ask, but it's too soon after the last time.
        case wait
    }

    struct State: Codable, Equatable {
        var lastAsk: Date?
        var failures = 0
        /// The situation when Claude was last asked.
        var moment: AOClaudeMoment?
    }

    static let defaultHold: TimeInterval = 30 * 60

    /// How long an answer stands. Increases and deep cuts never stand long without a fresh look.
    static func hold(_ answer: AOClaude.Answer) -> TimeInterval {
        let most: TimeInterval
        switch answer.scale {
        case 1.03...: most = 45 * 60
        case ..<0.6: most = 30 * 60
        case ..<0.971: most = 75 * 60
        default: most = 120 * 60
        }
        return min(max(answer.hold ?? defaultHold, 15 * 60), most)
    }

    /// If Claude can't be reached when an answer runs out, it's kept this much longer, then dropped (100%).
    static let grace: TimeInterval = 15 * 60

    static func step(_ m: AOClaudeMoment, answer: AOClaude.Answer?, state: State) -> Step {
        let urgent = m.glucose < 80 || (m.perMinute ?? 0) <= -2
        var gap: TimeInterval = urgent ? 10 * 60 : m.asleep ? 30 * 60 : 15 * 60
        for _ in 0..<min(state.failures, 3) { gap *= 2 }   // after failures, wait longer each time
        let mayAsk = state.lastAsk.map { m.date.timeIntervalSince($0) >= gap - 60 } ?? true
        let change = state.moment.flatMap { news(m, since: $0, scale: answer?.scale ?? 1) }

        if let answer, m.date >= answer.askedAt {
            let age = m.date.timeIntervalSince(answer.askedAt)
            // An increase that did its job: back to normal without asking.
            if answer.scale > 1, m.glucose < 120, (m.perMinute ?? 0) <= 0 { return .steady }
            if age < hold(answer) {
                if let change, mayAsk { return .ask(change) }
                return .hold
            }
            if abs(answer.scale - 1) >= 0.03 {
                if mayAsk { return .ask("checking whether \(AODecisionEngine.percent(answer.scale)) is still right") }
                return age < hold(answer) + grace ? .hold : .wait
            }
        }
        guard let reason = concern(m) ?? change else { return .steady }
        return mayAsk ? .ask(reason) : .wait
    }

    /// Something worth a decision in the situation itself.
    static func concern(_ m: AOClaudeMoment) -> String? {
        let rate = m.perMinute ?? 0
        if m.glucose < 80 { return "glucose is low" }
        if rate <= -2 { return "falling fast" }
        if m.siteProblem { return "possible site problem" }
        if m.glucose >= (m.asleep ? 190 : 175) { return "glucose is high" }
        if rate >= 2, m.glucose >= 130 { return "rising fast" }
        if let low = m.forecastLow, low < (m.asleep ? 70 : 75) { return "heading low" }
        if let high = m.forecastHigh, high >= (m.asleep ? 210 : 195) { return "heading high" }
        if let ratio = m.insulinRatio, ratio >= 2.2, m.glucose < 130 { return "a lot of insulin on board" }
        return nil
    }

    /// What Claude couldn't have known when it was last asked.
    static func news(_ m: AOClaudeMoment, since old: AOClaudeMoment, scale: Double) -> String? {
        let rate = m.perMinute ?? 0
        if scale > 1, m.glucose < 100 || rate <= -1.5 { return "coming down on more insulin" }
        if scale < 1, m.glucose >= 180, rate >= 0, old.glucose < 180 { return "high on less insulin" }
        if let expected = old.expected(at: m.date), abs(m.glucose - expected) >= (m.asleep ? 45 : 30) {
            return m.glucose > expected ? "higher than Loop expected" : "lower than Loop expected"
        }
        if let bolus = m.lastManualBolus, bolus > old.date { return "a new bolus" }
        if concern(m) != nil, concern(old) == nil { return concern(m) }
        guard !m.asleep else { return nil }
        if old.asleep { return "you're up" }
        if let signal = m.signals.subtracting(old.signals).sorted().first { return signal.prefix(1).lowercased() + signal.dropFirst() }
        return nil
    }
}
