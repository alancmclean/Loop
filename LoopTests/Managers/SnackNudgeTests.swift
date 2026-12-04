//
//  SnackNudgeTests.swift
//  LoopTests
//

import XCTest
@testable import Loop

final class SnackNudgeTests: XCTestCase {

    private let now = Date(timeIntervalSinceReferenceDate: 799_999_200) // on the hour, UTC
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(secondsFromGMT: 0)!
        return c
    }
    private var on: SnackNudgeSettings { var s = SnackNudgeSettings(); s.enabled = true; return s }

    /// 3 h of CGM every 5 min ending at `end`, at `latest` mg/dL with a steady slope (mg/dL per 5 min).
    private func cgm(latest: Double, per5Min slope: Double = 0, end: Date? = nil) -> [SnackNudgePoint] {
        let end = end ?? now
        return (0...36).map { i in
            SnackNudgePoint(date: end.addingTimeInterval(-Double(i) * 300), mgdl: latest - Double(i) * slope)
        }.reversed()
    }

    private func prediction(flat value: Double) -> [SnackNudgePoint] {
        (1...36).map { SnackNudgePoint(date: now.addingTimeInterval(Double($0) * 300), mgdl: value) }
    }

    private func run(_ glucose: [SnackNudgePoint], _ predicted: [SnackNudgePoint], _ settings: SnackNudgeSettings? = nil) -> SnackNudge.Result {
        SnackNudge.evaluate(glucose: glucose, predicted: predicted, settings: settings ?? on, now: now, calendar: utc)
    }

    func testOffByDefault() {
        XCTAssertFalse(SnackNudgeSettings().enabled)
        XCTAssertEqual(run(cgm(latest: 200), prediction(flat: 200), SnackNudgeSettings()).gate, .off)
    }

    func testActiveWhenHighAndStable() {
        let r = run(cgm(latest: 200), prediction(flat: 200))
        XCTAssertEqual(r.gate, .active)
        XCTAssertFalse(r.series.isEmpty)
        XCTAssertEqual(r.series.last?.date, now)
        XCTAssertGreaterThan(r.series.last!.mgdl, 200)
    }

    func testNeverBelowRealAndBounded() {
        let real = cgm(latest: 190, per5Min: 2)
        let r = run(real, prediction(flat: 200))
        XCTAssertEqual(r.gate, .active)
        let byDate = Dictionary(uniqueKeysWithValues: real.map { ($0.date, $0.mgdl) })
        for p in r.series {
            let truth = byDate[p.date]!
            XCTAssertGreaterThanOrEqual(p.mgdl, truth)
            XCTAssertLessThanOrEqual(p.mgdl - truth, SnackNudgeSettings.Strength.medium.maxOffset + 1e-9)
        }
    }

    func testOnlyLookbackDrawnAndNothingAfterLatestReading() {
        let r = run(cgm(latest: 200), prediction(flat: 200))
        XCTAssertGreaterThanOrEqual(r.series.first!.date, now.addingTimeInterval(-SnackNudge.lookback))
        XCTAssertTrue(r.series.allSatisfy { $0.date <= now })
    }

    func testHiddenBelowFloor() {
        XCTAssertEqual(run(cgm(latest: 119), prediction(flat: 130)).gate, .belowFloor)
        XCTAssertEqual(run(cgm(latest: 60), prediction(flat: 130)).gate, .belowFloor)
    }

    func testOffsetFadesToZeroAtFloor() {
        XCTAssertEqual(SnackNudge.offset(forReal: 120, maxOffset: 40), 0)
        XCTAssertEqual(SnackNudge.offset(forReal: 100, maxOffset: 40), 0)
        XCTAssertEqual(SnackNudge.offset(forReal: 150, maxOffset: 40), 20, accuracy: 1e-9)
        XCTAssertEqual(SnackNudge.offset(forReal: 250, maxOffset: 40), 40)
    }

    func testHiddenWhenFallingFast() {
        // Falling 2 mg/dL/min while still high.
        XCTAssertEqual(run(cgm(latest: 200, per5Min: -10), prediction(flat: 150)).gate, .falling)
    }

    func testHiddenWhenLoopPredictsLow() {
        var p = prediction(flat: 160)
        p[8] = SnackNudgePoint(date: p[8].date, mgdl: 95) // 45 min out
        XCTAssertEqual(run(cgm(latest: 160), p).gate, .predictedLow)
    }

    func testPredictedLowBeyondHorizonIgnored() {
        var p = prediction(flat: 160)
        p[20] = SnackNudgePoint(date: p[20].date, mgdl: 90) // 105 min out
        XCTAssertEqual(run(cgm(latest: 160), p).gate, .active)
    }

    func testHiddenWithoutPrediction() {
        XCTAssertEqual(run(cgm(latest: 200), []).gate, .noPrediction)
    }

    func testHiddenWhenStale() {
        XCTAssertEqual(run(cgm(latest: 200, end: now.addingTimeInterval(-11 * 60)), prediction(flat: 200)).gate, .staleData)
    }

    func testHiddenWithoutTrend() {
        XCTAssertEqual(run([SnackNudgePoint(date: now, mgdl: 200)], prediction(flat: 200)).gate, .trendUnknown)
    }

    func testHiddenWithNoData() {
        XCTAssertEqual(run([], prediction(flat: 200)).gate, .noData)
    }

    func testActiveHoursWrapPastMidnight() {
        var s = on
        s.activeFromHour = 20; s.activeToHour = 2
        func at(_ hour: Int) -> Date { utc.date(bySettingHour: hour, minute: 30, second: 0, of: now)! }
        XCTAssertTrue(s.isActive(at: at(21), calendar: utc))
        XCTAssertTrue(s.isActive(at: at(1), calendar: utc))
        XCTAssertFalse(s.isActive(at: at(12), calendar: utc))
        XCTAssertTrue(on.isActive(at: at(12), calendar: utc)) // default: all day
    }

    func testDayFactorSteadyWithinDayAndInRange() {
        let a = SnackNudge.dayFactor(for: now, calendar: utc)
        XCTAssertEqual(a, SnackNudge.dayFactor(for: now.addingTimeInterval(3600 * 5), calendar: utc))
        var seen = Set<Double>()
        for d in 0..<30 {
            let f = SnackNudge.dayFactor(for: now.addingTimeInterval(Double(d) * 86_400), calendar: utc)
            XCTAssertGreaterThanOrEqual(f, 0.7)
            XCTAssertLessThanOrEqual(f, 1.0)
            seen.insert(f)
        }
        XCTAssertGreaterThan(seen.count, 10)
    }

    func testSettingsDecodeMissingKeysAsDefaults() throws {
        let s = try JSONDecoder().decode(SnackNudgeSettings.self, from: Data("{\"enabled\":true}".utf8))
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.strength, .medium)
        XCTAssertEqual(s.activeFromHour, 0)
        XCTAssertEqual(s.activeToHour, 24)
    }
}
