//
//  HomeStatsTests.swift
//  LoopTests
//
//  Checks the numbers the home screen derives itself: the insulin-today comparison with a
//  typical day, "usually next" from moments like now, the chart's y range, and the
//  zoom/scroll viewport.
//

import XCTest
import HealthKit
@testable import Loop

final class HomeStatsTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private let hour: TimeInterval = 3600

    // MARK: - Insulin today vs typical

    func testComparisonUsesMedianOfOddCount() throws {
        let c = try XCTUnwrap(HomeInsulinComparison.make(today: 12, days: [8, 14, 10, 9, 11]))
        XCTAssertEqual(c.typical, 10, accuracy: 1e-9)
        XCTAssertEqual(c.percent, 20)
        XCTAssertFalse(c.isTypical)
    }

    func testComparisonAveragesMiddleTwoForEvenCount() throws {
        let c = try XCTUnwrap(HomeInsulinComparison.make(today: 7.5, days: [6, 8, 10, 12, 14, 16]))
        XCTAssertEqual(c.typical, 11, accuracy: 1e-9)   // (10 + 12) / 2
        XCTAssertEqual(c.percent, -32)                   // 7.5 / 11 = 0.6818 → -31.8 → -32
    }

    func testComparisonIgnoresDaysWithNoInsulin() throws {
        // Zeros are days with no data (e.g. phone off), not days of zero insulin.
        let c = try XCTUnwrap(HomeInsulinComparison.make(today: 10, days: [0, 0, 9, 10, 11, 12, 13]))
        XCTAssertEqual(c.typical, 11, accuracy: 1e-9)
    }

    func testComparisonNeedsFiveUsableDays() {
        XCTAssertNil(HomeInsulinComparison.make(today: 10, days: [9, 10, 11, 12, 0, 0, 0]))
        XCTAssertNotNil(HomeInsulinComparison.make(today: 10, days: [9, 10, 11, 12, 13]))
    }

    func testComparisonSkippedWhenTypicalTooSmall() {
        // Early in the day a percentage of a tiny total is meaningless.
        XCTAssertNil(HomeInsulinComparison.make(today: 1.5, days: [1.9, 1.8, 1.7, 1.9, 1.6]))
        XCTAssertNotNil(HomeInsulinComparison.make(today: 1.5, days: [2, 2, 2, 2, 2]))
    }

    func testTypicalThresholdIsTenPercent() {
        XCTAssertTrue(HomeInsulinComparison(today: 10.94, typical: 10).isTypical)   // 9.4% → 9
        XCTAssertFalse(HomeInsulinComparison(today: 10.96, typical: 10).isTypical)  // 9.6% → 10
        XCTAssertTrue(HomeInsulinComparison(today: 9.06, typical: 10).isTypical)    // -9.4% → -9
        XCTAssertFalse(HomeInsulinComparison(today: 9.04, typical: 10).isTypical)   // -9.6% → -10
        XCTAssertEqual(HomeInsulinComparison(today: 10, typical: 10).percent, 0)
    }

    // MARK: - Insulin left and pod expiry

    /// The parts of the Omnipod driver's saved state the home screen reads.
    private func podState(units: Double?, expiresAt: Date, extra: [String: Any] = [:]) -> [String: Any] {
        var measurements: [String: Any] = ["validTime": expiresAt.addingTimeInterval(-10 * hour), "delivered": 60.0]
        measurements["reservoirLevel"] = units
        let pod: [String: Any] = ["expiresAt": expiresAt, "lastInsulinMeasurements": measurements]
        return ["lowReservoirReminderValue": 20.0, "podState": pod.merging(extra) { $1 }]
    }

    func testPodAboveFiftyIgnoresThePreviousPodsReading() {
        let now = date(2026, 12, 29, 12)
        // Pods report 51.15 for "more than 50"; Loop's store still holds the last pod's 3.2 U.
        let s = HomeInsulinSupply.make(pumpIdentifier: "Omni", rawState: podState(units: 51.15, expiresAt: now.addingTimeInterval(38.5 * hour)),
                                       lastReading: (units: 3.2, date: now.addingTimeInterval(-hour)), now: now)
        XCTAssertEqual(s.amountText, "50+ U")
        XCTAssertFalse(s.isLow)
        XCTAssertEqual(s.expiryText(now: now), "Expires in 1 d 14 h")
        XCTAssertFalse(s.isExpiryUrgent(now: now))
    }

    func testPodAmountRoundsDownAndTurnsLowAtYourReminder() {
        let now = date(2026, 12, 29, 12)
        func supply(_ units: Double?) -> HomeInsulinSupply {
            HomeInsulinSupply.make(pumpIdentifier: "Omni", rawState: podState(units: units, expiresAt: now.addingTimeInterval(hour)), lastReading: nil, now: now)
        }
        XCTAssertEqual(supply(50).amountText, "50 U")
        XCTAssertEqual(supply(38.95).amountText, "38 U")
        XCTAssertFalse(supply(20.05).isLow)
        XCTAssertTrue(supply(20).isLow)
        XCTAssertEqual(supply(9.95).amountText, "9.9 U")
        XCTAssertEqual(supply(8.3).amountText, "8.3 U")
        XCTAssertEqual(supply(0).amountText, "0.0 U")
        XCTAssertNil(supply(nil).amountText)
    }

    func testPodExpiryCountsDownThenShowsTimeUntilItStops() {
        let expires = date(2026, 12, 29, 12)
        let s = HomeInsulinSupply.make(pumpIdentifier: "Omni", rawState: podState(units: 30, expiresAt: expires), lastReading: nil, now: expires)
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(-48 * hour)), "Expires in 2 d")
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(-6 * hour)), "Expires in 6 h")
        XCTAssertFalse(s.isExpiryUrgent(now: expires.addingTimeInterval(-6 * hour)))
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(-5 * hour - 20 * 60)), "Expires in 5 h 20 min")
        XCTAssertTrue(s.isExpiryUrgent(now: expires.addingTimeInterval(-5 * hour)))
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(-20)), "Expires in 1 min")
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(3 * hour)), "Expired, 5 h left")
        XCTAssertEqual(s.expiryText(now: expires.addingTimeInterval(8 * hour)), "Expired")
    }

    func testStoppedOrMissingPodHasNoCountdown() {
        let now = date(2026, 12, 29, 12)
        let stopped = HomeInsulinSupply.make(pumpIdentifier: "Omni", rawState: podState(units: 30, expiresAt: now.addingTimeInterval(20 * hour), extra: ["deliveryStoppedAt": now]),
                                             lastReading: nil, now: now)
        XCTAssertNil(stopped.expiresAt)
        XCTAssertEqual(stopped.expiryText(now: now), "Pod stopped")

        let none = HomeInsulinSupply.make(pumpIdentifier: "Omni", rawState: [:], lastReading: (units: 12, date: now), now: now)
        XCTAssertEqual(none.amountText, "No pod")
        XCTAssertNil(none.expiryText(now: now))
    }

    func testOtherPumpsUseTheStoredReadingWhileItsRecent() {
        let now = date(2026, 12, 29, 12)
        let fresh = HomeInsulinSupply.make(pumpIdentifier: "Dana", rawState: [:], lastReading: (units: 142.6, date: now.addingTimeInterval(-hour)), now: now)
        XCTAssertEqual(fresh.amountText, "142 U")
        XCTAssertNil(fresh.expiryText(now: now))
        let old = HomeInsulinSupply.make(pumpIdentifier: "Dana", rawState: [:], lastReading: (units: 142.6, date: now.addingTimeInterval(-7 * hour)), now: now)
        XCTAssertNil(old.amountText)
    }

    // MARK: - Insulin on past days up to the same time

    func testSameTimeTotalsCountsBolusesBeforeCutoffOnly() {
        let now = date(2026, 12, 6, 9, 0)
        let doses = [
            AOInsulinDose(start: date(2026, 12, 5, 8, 0), end: date(2026, 12, 5, 8, 0), units: 3),   // counted
            AOInsulinDose(start: date(2026, 12, 5, 9, 30), end: date(2026, 12, 5, 9, 30), units: 5), // after 9:00
            AOInsulinDose(start: date(2026, 12, 4, 0, 0), end: date(2026, 12, 4, 0, 0), units: 2),   // at midnight: counted
        ]
        let totals = HomeInsulinHistoryLoader.sameTimeTotals(doses: doses, now: now, days: 3, calendar: calendar)
        XCTAssertEqual(totals.count, 3)
        XCTAssertEqual(totals[0], 3, accuracy: 1e-9)   // Dec 5
        XCTAssertEqual(totals[1], 2, accuracy: 1e-9)   // Dec 4
        XCTAssertEqual(totals[2], 0, accuracy: 1e-9)   // Dec 3: nothing
    }

    func testSameTimeTotalsProratesBasalAcrossCutoff() {
        let now = date(2026, 12, 6, 7, 0)
        // 2 U over 06:00–08:00: half falls before 07:00.
        let doses = [AOInsulinDose(start: date(2026, 12, 5, 6, 0), end: date(2026, 12, 5, 8, 0), units: 2)]
        let totals = HomeInsulinHistoryLoader.sameTimeTotals(doses: doses, now: now, days: 1, calendar: calendar)
        XCTAssertEqual(totals[0], 1, accuracy: 1e-9)
    }

    func testSameTimeTotalsSplitsDoseAcrossMidnight() {
        let now = date(2026, 12, 6, 7, 0)
        // 2 U over Dec 4 23:00 – Dec 5 01:00: only the hour after midnight belongs to Dec 5.
        let doses = [AOInsulinDose(start: date(2026, 12, 4, 23, 0), end: date(2026, 12, 5, 1, 0), units: 2)]
        let totals = HomeInsulinHistoryLoader.sameTimeTotals(doses: doses, now: now, days: 2, calendar: calendar)
        XCTAssertEqual(totals[0], 1, accuracy: 1e-9)   // Dec 5, 00:00–01:00
        XCTAssertEqual(totals[1], 0, accuracy: 1e-9)   // Dec 4's window is 00:00–07:00; 23:00 is outside
    }

    func testSameTimeTotalsUsesClockTimeOnClockChangeDay() {
        // Clocks went back on Nov 1, 2026 (a 25-hour day). At 7:00 on Nov 2, "the same time" on
        // Nov 1 is 7:00 on the clock, not 7 hours of elapsed time after midnight (which is 6:00).
        let now = date(2026, 11, 2, 7, 0)
        let doses = [AOInsulinDose(start: date(2026, 11, 1, 6, 30), end: date(2026, 11, 1, 6, 30), units: 4)]
        let totals = HomeInsulinHistoryLoader.sameTimeTotals(doses: doses, now: now, days: 1, calendar: calendar)
        XCTAssertEqual(totals[0], 4, accuracy: 1e-9)
    }

    // MARK: - Usually next

    private let base = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// One day of 5-minute readings: 120 for an hour, falling 2 mg/dL/min to 70 at minute 85,
    /// then rising 1.5 mg/dL/min until `rebound`. So at minute 80 it reads 80 and is falling 2/min.
    private func lowDay(_ d: Int, rebound: Double = 190, minutes: Int = 400) -> [AOGlucosePoint] {
        let start = base.addingTimeInterval(Double(d) * 86400)
        return stride(from: 0, through: minutes, by: 5).map { m in
            let m = Double(m)
            let g = m < 60 ? 120 : m <= 85 ? 120 - 2 * (m - 60) : min(rebound, 70 + 1.5 * (m - 85))
            return AOGlucosePoint(date: start.addingTimeInterval(m * 60), mgdl: g)
        }
    }

    /// One day flat at `level`.
    private func flatDay(_ d: Int, level: Double, minutes: Int = 400) -> [AOGlucosePoint] {
        let start = base.addingTimeInterval(Double(d) * 86400)
        return stride(from: 0, through: minutes, by: 5).map { AOGlucosePoint(date: start.addingTimeInterval(Double($0) * 60), mgdl: level) }
    }

    private var now: Date { base.addingTimeInterval(60 * 86400) }

    func testSituationRateUsesReadingAbout15MinutesBefore() throws {
        let recent = stride(from: -30, through: 0, by: 5).map { m in
            AOGlucosePoint(date: now.addingTimeInterval(Double(m) * 60), mgdl: 100 + 2 * Double(m))
        }
        let s = try XCTUnwrap(HomeOutcome.situation(from: recent))
        XCTAssertEqual(s.mgdl, 100, accuracy: 1e-9)
        XCTAssertEqual(s.rate, 2, accuracy: 1e-9)   // rising 2 mg/dL per minute
        XCTAssertEqual(s.date, now)
        // Readings only 5 minutes apart with nothing 10–20 minutes back: no rate yet.
        XCTAssertNil(HomeOutcome.situation(from: Array(recent.suffix(2))))
    }

    func testValueInterpolatesButNotAcrossGaps() {
        let pts = [AOGlucosePoint(date: now, mgdl: 100),
                   AOGlucosePoint(date: now.addingTimeInterval(10 * 60), mgdl: 120),
                   AOGlucosePoint(date: now.addingTimeInterval(40 * 60), mgdl: 200)]
        XCTAssertEqual(HomeOutcome.value(at: now.addingTimeInterval(5 * 60), in: pts) ?? -1, 110, accuracy: 1e-9)
        XCTAssertEqual(HomeOutcome.value(at: now, in: pts) ?? -1, 100, accuracy: 1e-9)
        XCTAssertNil(HomeOutcome.value(at: now.addingTimeInterval(25 * 60), in: pts))   // 30-minute gap
        XCTAssertNil(HomeOutcome.value(at: now.addingTimeInterval(50 * 60), in: pts))   // after the data
    }

    func testFallingLowShowsUsualReboundAndIgnoresOtherSituations() throws {
        var pts = (1...8).flatMap { lowDay($0) }
        // Also at 80 but flat, or rising: not the same situation, so these must not count.
        pts += (11...18).flatMap { flatDay($0, level: 80) }
        pts += (21...28).map { d -> [AOGlucosePoint] in
            let start = base.addingTimeInterval(Double(d) * 86400)
            return stride(from: 0, through: 400, by: 5).map { AOGlucosePoint(date: start.addingTimeInterval(Double($0) * 60), mgdl: 40 + Double($0) * 0.5) }
        }.flatMap { $0 }
        pts.sort { $0.date < $1.date }
        let situation = HomeOutcome.Situation(date: now, mgdl: 80, rate: -2)
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: situation) { $0 })

        XCTAssertEqual(outcome.episodes, 8)
        XCTAssertEqual(outcome.bins.first?.date, now)
        XCTAssertEqual(outcome.bins.first?.median ?? -1, 80, accuracy: 1e-9)
        XCTAssertEqual(outcome.bins.count, 19)                                   // 0…180 min every 10
        XCTAssertEqual(outcome.bins[1].median, 77.5, accuracy: 1e-9)             // +10 min: down to 70, then up 1.5 × 5
        guard case .rises(let to, let after) = outcome.tendency else { return XCTFail("expected a rise, got \(outcome.tendency)") }
        XCTAssertEqual(to, 190, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(after, 90 * 60)
    }

    func testPathsAreShiftedToStartAtNow() throws {
        let pts = (1...8).flatMap { lowDay($0) }
        // 84 is within the level tolerance of the past 80s; each path keeps its shape, moved up 4.
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 84, rate: -2)) { $0 })
        XCTAssertEqual(outcome.bins.first?.median ?? -1, 84, accuracy: 1e-9)
        XCTAssertEqual(outcome.bins.last?.median ?? -1, 194, accuracy: 1e-9)
    }

    func testBandsArePercentilesAcrossEpisodes() throws {
        // Rebounds to 150, 160, … 220.
        let pts = (1...8).flatMap { lowDay($0, rebound: 140 + Double($0) * 10) }
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2)) { $0 })
        let last = try XCTUnwrap(outcome.bins.last)
        XCTAssertEqual(last.median, 185, accuracy: 1e-9)          // (180 + 190) / 2
        XCTAssertEqual(last.lowerQuartile, 167.5, accuracy: 1e-9)
        XCTAssertEqual(last.upperQuartile, 202.5, accuracy: 1e-9)
        XCTAssertEqual(last.low, 157, accuracy: 1e-9)             // 10th percentile, interpolated
        XCTAssertEqual(last.high, 213, accuracy: 1e-9)            // 90th percentile, interpolated
    }

    func testNeedsSixEpisodes() {
        let five = (1...5).flatMap { lowDay($0) }
        XCTAssertNil(HomeOutcome.build(points: five, situation: .init(date: now, mgdl: 80, rate: -2)) { $0 })
        let six = (1...6).flatMap { lowDay($0) }
        XCTAssertNotNil(HomeOutcome.build(points: six, situation: .init(date: now, mgdl: 80, rate: -2)) { $0 })
    }

    func testWidensMatchWhenTooFewAreClose() throws {
        // Past lows fell at 2/min; now is falling 2.6/min, outside the normal 0.5 tolerance
        // but inside the 1.5× widened one.
        let pts = (1...8).flatMap { lowDay($0) }
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2.6)) { $0 })
        XCTAssertEqual(outcome.episodes, 8)
        // Beyond twice the tolerance (1.0): no match at all.
        XCTAssertNil(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -3.2)) { $0 })
    }

    func testLongStretchAtOneLevelCountsOnce() throws {
        // Seven days each flat at 80 for hours: seven episodes, not hundreds of matching readings.
        let pts = (1...7).flatMap { flatDay($0, level: 80) }
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: 0)) { $0 })
        XCTAssertEqual(outcome.episodes, 7)
        XCTAssertEqual(outcome.tendency, .steady)
    }

    func testStopsWhereTooFewPathsHaveData() throws {
        // Readings end at minute 200, so paths from minute 80 have data for 120 minutes.
        let pts = (1...8).flatMap { lowDay($0, minutes: 200) }
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2)) { $0 })
        XCTAssertEqual(outcome.bins.count, 13)   // 0…120 min
    }

    func testHighThatUsuallyDropsTooFar() throws {
        // From 250 falling 1/min, past days kept dropping to 75 (an overcorrection).
        let pts = (1...8).flatMap { d -> [AOGlucosePoint] in
            let start = base.addingTimeInterval(Double(d) * 86400)
            return stride(from: 0, through: 400, by: 5).map { m in
                AOGlucosePoint(date: start.addingTimeInterval(Double(m) * 60), mgdl: max(75, 280 - Double(m)))
            }
        }
        // 250 is at minute 30.
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 250, rate: -1)) { $0 })
        guard case .falls(let to, let after) = outcome.tendency else { return XCTFail("expected a fall, got \(outcome.tendency)") }
        XCTAssertEqual(to, 75, accuracy: 1e-9)
        XCTAssertEqual(after, 180 * 60, accuracy: 1e-9)   // 250 → 75 takes 175 min; first step at or past it is 180
    }

    func testConvertsToDisplayUnit() throws {
        let pts = (1...8).flatMap { lowDay($0) }
        let mmol: (Double) -> Double = { HKQuantity(unit: .milligramsPerDeciliter, doubleValue: $0).doubleValue(for: .millimolesPerLiter) }
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2), convert: mmol))
        XCTAssertEqual(outcome.bins.last?.median ?? -1, 10.55, accuracy: 0.02)   // 190 mg/dL
        guard case .rises(let to, _) = outcome.tendency else { return XCTFail() }
        XCTAssertEqual(to, 10.55, accuracy: 0.02)
    }

    // MARK: - Usually next: insulin on board and activity

    /// Features by day: days below 10 get `a`, days from 10 get `b`.
    private func features(_ a: (Double?, HomeOutcome.Activity), _ b: (Double?, HomeOutcome.Activity)) -> (Date) -> (iob: Double?, activity: HomeOutcome.Activity) {
        let base = self.base
        return { date in
            let day = Int(date.timeIntervalSince(base) / 86400)
            let f = day < 10 ? a : b
            return (iob: f.0, activity: f.1)
        }
    }

    func testMatchesInsulinOnBoard() throws {
        // Days 1–8: little insulin active, rebound to 190. Days 11–18: 3 U active, keep dropping to 55.
        let pts = ((1...8).flatMap { lowDay($0, rebound: 190) } + (11...18).flatMap { lowDay($0, rebound: 55) }).sorted { $0.date < $1.date }
        let f = features((0.5, .still), (3.0, .still))

        let heavy = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2, iob: 3.0), convert: { $0 }, features: f))
        XCTAssertEqual(heavy.episodes, 8)
        XCTAssertEqual(heavy.match, HomeOutcome.Match(insulin: true, exactActivity: true))
        XCTAssertEqual(heavy.bins.last?.median ?? -1, 55, accuracy: 1e-9)

        let light = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2, iob: 0.5), convert: { $0 }, features: f))
        XCTAssertEqual(light.bins.last?.median ?? -1, 190, accuracy: 1e-9)

        // Without insulin data the two kinds of day are mixed.
        let mixed = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2)) { $0 })
        XCTAssertEqual(mixed.episodes, 16)
        XCTAssertEqual(mixed.bins.last?.median ?? -1, (55 + 190) / 2, accuracy: 1e-9)
    }

    func testDropsInsulinWhenNothingSimilar() throws {
        let pts = (1...8).flatMap { lowDay($0) }
        let f = features((0.5, .still), (0.5, .still))
        // 10 U on board never happened before: fall back to glucose and activity.
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2, iob: 10), convert: { $0 }, features: f))
        XCTAssertEqual(outcome.match, HomeOutcome.Match(insulin: false, exactActivity: true))
        XCTAssertEqual(outcome.episodes, 8)
    }

    func testExerciseIsNeverMixedWithRest() throws {
        // Days 1–8 at rest rebound to 190; only three exercise days (dropping to 55).
        let pts = ((1...8).flatMap { lowDay($0, rebound: 190) } + (11...13).flatMap { lowDay($0, rebound: 55) }).sorted { $0.date < $1.date }
        let f = features((nil, .still), (nil, .exercise))
        // Exercising now: three exercise moments aren't enough, and resting ones don't stand in.
        XCTAssertNil(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2, activity: .exercise), convert: { $0 }, features: f))
        // At rest now: the exercise days are left out.
        let rest = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2), convert: { $0 }, features: f))
        XCTAssertEqual(rest.episodes, 8)
        XCTAssertEqual(rest.bins.last?.median ?? -1, 190, accuracy: 1e-9)
    }

    func testLoosensActivityToExerciseOrNot() throws {
        // Moving now, but only four past "moving" moments; eight at rest.
        let pts = ((1...4).flatMap { lowDay($0, rebound: 120) } + (11...18).flatMap { lowDay($0, rebound: 190) }).sorted { $0.date < $1.date }
        let f = features((nil, .moving), (nil, .still))
        let outcome = try XCTUnwrap(HomeOutcome.build(points: pts, situation: .init(date: now, mgdl: 80, rate: -2, activity: .moving), convert: { $0 }, features: f))
        XCTAssertEqual(outcome.match, HomeOutcome.Match(insulin: false, exactActivity: false))
        XCTAssertEqual(outcome.episodes, 12)
    }

    // MARK: - Insulin on board and activity at a moment

    func testContextInsulinOnBoardMatchesAdaptiveModel() {
        let t = date(2026, 12, 6, 12)
        let doses = [AOInsulinDose(start: t.addingTimeInterval(-3600), end: t.addingTimeInterval(-3600), units: 4, isBolus: true),
                     AOInsulinDose(start: t.addingTimeInterval(-2 * 3600), end: t.addingTimeInterval(-1.5 * 3600), units: 0.5),
                     AOInsulinDose(start: t.addingTimeInterval(-20 * 3600), end: t.addingTimeInterval(-20 * 3600), units: 6, isBolus: true),
                     AOInsulinDose(start: t.addingTimeInterval(600), end: t.addingTimeInterval(600), units: 9, isBolus: true)] // after t
        let context = HomeOutcomeContext(doses: doses, workouts: [], steps: [])
        XCTAssertEqual(context.iob(at: t), AOInsulinModel.onBoard(doses, at: t), accuracy: 1e-9)
        XCTAssertGreaterThan(context.iob(at: t), 3)       // most of the 4 U bolus an hour ago is still active
        XCTAssertLessThan(context.iob(at: t), 4.5)
    }

    func testContextActivity() {
        let ride = AOWorkout(start: date(2026, 12, 6, 10), end: date(2026, 12, 6, 11))
        let context = HomeOutcomeContext(doses: [], workouts: [ride], steps: [])
        XCTAssertEqual(context.activity(at: date(2026, 12, 6, 9, 50)), .still)        // before
        XCTAssertEqual(context.activity(at: date(2026, 12, 6, 10, 30)), .exercise)    // during
        XCTAssertEqual(context.activity(at: date(2026, 12, 6, 13, 30)), .exercise)    // 2.5 h after
        XCTAssertEqual(context.activity(at: date(2026, 12, 6, 15)), .moving)          // 4 h after
        XCTAssertEqual(context.activity(at: date(2026, 12, 6, 23, 30)), .still)       // 12.5 h after

        let short = HomeOutcomeContext(doses: [], workouts: [AOWorkout(start: date(2026, 12, 6, 18), end: date(2026, 12, 6, 18, 10))], steps: [])
        XCTAssertEqual(short.activity(at: date(2026, 12, 6, 18, 5)), .still)          // under 20 minutes doesn't count

        let t = date(2026, 12, 6, 12)
        let walking = HomeOutcomeContext(doses: [], workouts: [], steps: [AOMetricSample(date: t.addingTimeInterval(-30 * 60), value: 1200)])
        XCTAssertEqual(walking.activity(at: t), .moving)
        let sitting = HomeOutcomeContext(doses: [], workouts: [], steps: [AOMetricSample(date: t.addingTimeInterval(-30 * 60), value: 800),
                                                                          AOMetricSample(date: t.addingTimeInterval(-3 * 3600), value: 5000)]) // too long ago
        XCTAssertEqual(sitting.activity(at: t), .still)
    }

    func testContextMergeSplitsAtBoundary() {
        let b = date(2026, 12, 5, 12)
        func bolus(_ t: Date) -> AOInsulinDose { AOInsulinDose(start: t, end: t, units: 1) }
        let older = HomeOutcomeContext(doses: [bolus(b.addingTimeInterval(-3600)), bolus(b.addingTimeInterval(3600))], workouts: [], steps: [])
        let recent = HomeOutcomeContext(doses: [bolus(b.addingTimeInterval(-1800)), bolus(b.addingTimeInterval(1800))], workouts: [], steps: [])
        let merged = HomeOutcomeContext.merged(older: older, recent: recent, boundary: b)
        XCTAssertEqual(merged.doses.map(\.start), [b.addingTimeInterval(-3600), b.addingTimeInterval(1800)])
    }

    // MARK: - Chart y range

    func testYDomainFitsVisibleValuesInStepsOf20() {
        let model = HomeViewModel()
        model.unit = .milligramsPerDeciliter
        model.setViewport(start: -3 * hour, span: 6 * hour)
        let now = Date()
        model.glucose = [HomeChartPoint(date: now.addingTimeInterval(-hour), value: 95),
                         HomeChartPoint(date: now, value: 150),
                         HomeChartPoint(date: now.addingTimeInterval(-10 * hour), value: 300)] // off screen: ignored
        model.targetRange = 100...120
        // 95 − 20 → 75 → down to 60; 150 + 10 → 160 → up to the next 10: 160.
        XCTAssertEqual(model.yDomain, 60...160)
    }

    func testYDomainLeavesOnlyHalfAStepAboveTheHighest() {
        let model = HomeViewModel()
        model.unit = .milligramsPerDeciliter
        model.setViewport(start: -3 * hour, span: 6 * hour)
        let now = Date()
        model.glucose = [HomeChartPoint(date: now.addingTimeInterval(-hour), value: 205),
                         HomeChartPoint(date: now, value: 167)]
        model.targetRange = 100...120
        // 205 + 10 → 215 → up to 220 (it was 240: a fifth of the chart left empty at the top).
        XCTAssertEqual(model.yDomain, 80...220)

        model.unit = .millimolesPerLiter
        model.glucose = [HomeChartPoint(date: now.addingTimeInterval(-hour), value: 11.3),
                         HomeChartPoint(date: now, value: 9.3)]
        model.targetRange = 5.6...6.7
        // 11.3 + 0.5 → 11.8 → up to 12.0; 5.6 − 1 → 4.6 → down to 4.
        XCTAssertEqual(model.yDomain, 4...12)
    }

    func testYLabelsDropTheDecimalOnWholeMmolValues() {
        let model = HomeViewModel()
        model.unit = .millimolesPerLiter
        XCTAssertEqual(model.formatTick(8), "8")
        XCTAssertEqual(model.formatTick(10.0), "10")
        XCTAssertEqual(model.formatTick(5.5), "5.5")
        // Readings elsewhere keep their decimal.
        XCTAssertEqual(model.format(8), "8.0")

        model.unit = .milligramsPerDeciliter
        XCTAssertEqual(model.formatTick(150), "150")
    }

    // MARK: - Zoom and scroll

    func testZoomKeepsTimeUnderFingers() {
        let model = HomeViewModel()
        model.setViewport(start: -3 * hour, span: 6 * hour)
        // A quarter of the way across is −1.5 h. Zoom in 2×: span 3 h, and −1.5 h stays a quarter across.
        model.zoom(by: 2, aroundFraction: 0.25)
        XCTAssertEqual(model.span, 3 * hour, accuracy: 1e-6)
        XCTAssertEqual(model.start + 0.25 * model.span, -1.5 * hour, accuracy: 1e-6)
    }

    func testZoomLimits() {
        let model = HomeViewModel()
        model.setViewport(start: -3 * hour, span: 6 * hour)
        model.zoom(by: 100, aroundFraction: 0.5)
        XCTAssertEqual(model.span, HomeViewModel.spanRange.lowerBound, accuracy: 1e-6)   // 1 h
        model.zoom(by: 0.001, aroundFraction: 0.5)
        XCTAssertEqual(model.span, HomeViewModel.spanRange.upperBound, accuracy: 1e-6)   // 30 h
        // Fully zoomed out shows exactly the loaded data: 24 h back to 6 h ahead.
        XCTAssertEqual(model.start, -HomeViewModel.maxPast, accuracy: 1e-6)
    }

    func testPanStopsAtEdgesOfData() {
        let model = HomeViewModel()
        model.setViewport(start: -3 * hour, span: 6 * hour)
        model.pan(byFraction: 1)          // drag right one width: back 6 h
        XCTAssertEqual(model.start, -9 * hour, accuracy: 1e-6)
        model.pan(byFraction: 10)         // far back: stops at 24 h ago
        XCTAssertEqual(model.start, -HomeViewModel.maxPast, accuracy: 1e-6)
        XCTAssertTrue(model.isNowHidden)
        model.pan(byFraction: -10)        // far forward: stops at the live position, now in the middle
        XCTAssertEqual(model.start, -3 * hour, accuracy: 1e-6)
        XCTAssertFalse(model.isNowHidden)
        // Zoomed out to 20 h, the live position shows the whole 6 h prediction.
        model.setViewport(start: 0, span: 20 * hour)
        XCTAssertEqual(model.start + model.span, HomeViewModel.maxFuture, accuracy: 1e-6)
    }

    func testScrolledBackChartReturnsToNowWhenLeftAlone() {
        let model = HomeViewModel()
        let t0 = Date()
        model.setViewport(start: -3 * hour, span: 6 * hour)
        XCTAssertFalse(model.isAwayFromNow)
        model.pan(byFraction: 2)          // back 12 h: last night
        model.noteMoved(at: t0)
        XCTAssertTrue(model.isNowHidden)
        // Still being looked at: stays put.
        model.returnToNowIfIdle(now: t0.addingTimeInterval(60))
        XCTAssertTrue(model.isNowHidden)
        // Left alone: back to now, keeping the zoom.
        model.returnToNowIfIdle(now: t0.addingTimeInterval(HomeViewModel.returnToNowAfter))
        XCTAssertFalse(model.isAwayFromNow)
        XCTAssertEqual(model.start, -3 * hour, accuracy: 1e-6)
        XCTAssertEqual(model.span, 6 * hour, accuracy: 1e-6)
    }

    func testShowNowCentresOrShowsWholePrediction() {
        let model = HomeViewModel()
        model.setViewport(start: -20 * hour, span: 6 * hour)
        model.showNow()
        XCTAssertEqual(model.start, -3 * hour, accuracy: 1e-6)    // now in the middle
        model.setViewport(start: -24 * hour, span: 20 * hour)
        model.showNow()
        XCTAssertEqual(model.start, -14 * hour, accuracy: 1e-6)   // 6 h ahead (all of the prediction), 14 h back
    }

    // MARK: - Chart y labels

    func testYLabelChipMatchesTheTargetBandBehindIt() {
        let domain = 70.0...220.0   // 2% of the height = 3 mg/dL
        let band = 100.0...120.0
        // "100" sits just above its gridline, inside the band.
        XCTAssertTrue(HomeGlucoseChartView.labelSitsInTargetBand(100, targetRange: band, yDomain: domain))
        // "150" and "200" are on the screen background.
        XCTAssertFalse(HomeGlucoseChartView.labelSitsInTargetBand(150, targetRange: band, yDomain: domain))
        XCTAssertFalse(HomeGlucoseChartView.labelSitsInTargetBand(200, targetRange: band, yDomain: domain))
        // A label on the band's top edge is drawn above the band.
        XCTAssertFalse(HomeGlucoseChartView.labelSitsInTargetBand(120, targetRange: band, yDomain: domain))
        // A gridline just below the band still puts the label's middle inside it.
        XCTAssertTrue(HomeGlucoseChartView.labelSitsInTargetBand(98, targetRange: band, yDomain: domain))
        // No target range: always the background.
        XCTAssertFalse(HomeGlucoseChartView.labelSitsInTargetBand(100, targetRange: nil, yDomain: domain))
    }

    func testTargetLabelShowsRangeOrSingleValue() {
        let mgdl: (Double) -> String = { String(Int($0.rounded())) }
        let mmol: (Double) -> String = { String(format: "%.1f", $0) }
        XCTAssertEqual(HomeGlucoseChartView.targetText(100...120, format: mgdl), "Target 100–120")
        XCTAssertEqual(HomeGlucoseChartView.targetText(110...110, format: mgdl), "Target 110")
        XCTAssertEqual(HomeGlucoseChartView.targetText(5.56...6.66, format: mmol), "Target 5.6–6.7")
        // Values that round to the same number show once.
        XCTAssertEqual(HomeGlucoseChartView.targetText(109.8...110.2, format: mgdl), "Target 110")
    }
}

// MARK: - Insulin history screen

final class InsulinHistorySummaryTests: XCTestCase {

    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    private func bolus(_ d: Date, _ units: Double) -> InsulinHistorySummary.Dose {
        .init(start: d, end: d, units: units)
    }

    /// `units` at 06:00 on `daysAgo` days before Dec 6, 2026.
    private func day(_ daysAgo: Int, _ units: Double) -> InsulinHistorySummary.Dose {
        bolus(calendar.date(byAdding: .day, value: -daysAgo, to: date(2026, 12, 6, 6))!, units)
    }

    private let now = { () -> Date in
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c.date(from: DateComponents(year: 2026, month: 12, day: 6, hour: 12))!
    }()

    func testTypicalDayWeekAverageAndDaysUnderGoal() throws {
        // Days 1–3: 10 U; day 4: nothing; days 5–7: 20 U; days 8–10: 100 U.
        var past = [1, 2, 3].map { day($0, 10) } + [5, 6, 7].map { day($0, 20) }
        past += [8, 9, 10].map { day($0, 100) }
        let s = InsulinHistorySummary.build(past: past, today: [], days: 10, now: now, calendar: calendar)
        XCTAssertEqual(s.dayCount, 9)                                     // the empty day doesn't count
        XCTAssertEqual(try XCTUnwrap(s.typicalTotal), 20, accuracy: 1e-9) // median of the 9 totals
        XCTAssertEqual(try XCTUnwrap(s.weekAverage), 15, accuracy: 1e-9)  // days 1–7 with data: (3×10 + 3×20) / 6
        XCTAssertEqual(s.daysAtOrUnder(15), 3)
        XCTAssertEqual(s.daysAtOrUnder(20), 6)                            // "at or under" includes equal
        XCTAssertEqual(s.daysAtOrUnder(5), 0)
    }

    func testTypicalDayNeedsFiveDaysWithData() {
        let four = InsulinHistorySummary.build(past: (1...4).map { day($0, 10) }, today: [], days: 30, now: now, calendar: calendar)
        XCTAssertNil(four.typicalTotal)
        XCTAssertNil(four.projectedTotal)
        XCTAssertTrue(four.bins.isEmpty)
        XCTAssertEqual(try XCTUnwrap(four.weekAverage), 10, accuracy: 1e-9)  // the average only needs one day
        let five = InsulinHistorySummary.build(past: (1...5).map { day($0, 10) }, today: [], days: 30, now: now, calendar: calendar)
        XCTAssertEqual(try XCTUnwrap(five.typicalTotal), 10, accuracy: 1e-9)
    }

    func testTodayTotalStopsAtNowAndProratesBasal() {
        let today: [InsulinHistorySummary.Dose] = [
            bolus(date(2026, 12, 6, 8), 3),                                       // before now
            bolus(date(2026, 12, 6, 13), 5),                                      // after now: not yet
            .init(start: date(2026, 12, 6, 11), end: date(2026, 12, 6, 13), units: 2), // half by 12:00
        ]
        let s = InsulinHistorySummary.build(past: [], today: today, days: 7, now: now, calendar: calendar)
        XCTAssertEqual(s.todayTotal, 4, accuracy: 1e-9)
        XCTAssertEqual(s.today.last?.value ?? -1, 4, accuracy: 1e-9)
        XCTAssertEqual(s.today.first?.value ?? -1, 0, accuracy: 1e-9)   // starts at zero at midnight
    }

    func testDoseAcrossMidnightIsSplitBetweenDays() throws {
        // 2 U over Dec 4 23:00 – Dec 5 01:00: 1 U to each day.
        var past = [InsulinHistorySummary.Dose(start: date(2026, 12, 4, 23), end: date(2026, 12, 5, 1), units: 2)]
        past += [day(1, 9), day(2, 9)]
        let s = InsulinHistorySummary.build(past: past, today: [], days: 2, now: now, calendar: calendar)
        XCTAssertEqual(s.dayTotals.count, 2)
        for total in s.dayTotals { XCTAssertEqual(total, 10, accuracy: 1e-9) }
    }

    func testProjectionAddsMedianOfWhatPastDaysAddedFromNow() throws {
        // Each past day: 4 U in the morning, then 1–5 U in the evening.
        var past: [InsulinHistorySummary.Dose] = []
        for k in 1...5 {
            let morning = calendar.date(byAdding: .day, value: -k, to: date(2026, 12, 6, 6))!
            let evening = calendar.date(byAdding: .day, value: -k, to: date(2026, 12, 6, 18))!
            past += [bolus(morning, 4), bolus(evening, Double(k))]
        }
        let today = [bolus(date(2026, 12, 6, 7), 6)]
        let s = InsulinHistorySummary.build(past: past, today: today, days: 5, now: now, calendar: calendar)
        // 6 U so far + median(1, 2, 3, 4, 5) = 9 U.
        XCTAssertEqual(try XCTUnwrap(s.projectedTotal), 9, accuracy: 1e-9)
        XCTAssertEqual(s.projected.first?.value ?? -1, 6, accuracy: 1e-9)        // starts from today's total
        XCTAssertEqual(try XCTUnwrap(s.typicalTotal), 7, accuracy: 1e-9)        // median of 5…9
    }
}
