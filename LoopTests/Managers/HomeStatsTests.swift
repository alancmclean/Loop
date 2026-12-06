//
//  HomeStatsTests.swift
//  LoopTests
//
//  Checks the numbers the home screen derives itself: the insulin-today comparison with a
//  typical day, the past-days glucose bands on the chart, the chart's y range, and the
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

    // MARK: - Past-days glucose bands

    /// One reading per day at `minute` past the window start, for each value (day 1 gets values[0]).
    private func points(window: ClosedRange<Date>, minute: Double, values: [Double]) -> [AOGlucosePoint] {
        values.enumerated().map { i, v in
            let dayStart = calendar.date(byAdding: .day, value: -(i + 1), to: window.lowerBound)!
            return AOGlucosePoint(date: dayStart.addingTimeInterval(minute * 60), mgdl: v)
        }.sorted { $0.date < $1.date }
    }

    func testHistoryPercentiles() throws {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        let pts = points(window: window, minute: 5, values: [100, 110, 120, 130, 140])
        let history = HomeHistory.build(points: pts, days: 5, window: window, calendar: calendar) { $0 }
        XCTAssertEqual(history.bins.count, 1)
        let bin = try XCTUnwrap(history.bins.first)
        XCTAssertEqual(bin.median, 120, accuracy: 1e-9)
        XCTAssertEqual(bin.lowerQuartile, 110, accuracy: 1e-9)
        XCTAssertEqual(bin.upperQuartile, 130, accuracy: 1e-9)
        XCTAssertEqual(bin.low, 104, accuracy: 1e-9)    // 10th percentile, interpolated
        XCTAssertEqual(bin.high, 136, accuracy: 1e-9)   // 90th percentile, interpolated
        XCTAssertEqual(history.band, 104...136)
    }

    func testHistoryBinIsCentredInItsSlot() throws {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        // 25 minutes in → third 10-minute slot (20–30), centred at 25.
        let pts = points(window: window, minute: 25, values: [100, 100, 100])
        let history = HomeHistory.build(points: pts, days: 3, window: window, calendar: calendar) { $0 }
        let bin = try XCTUnwrap(history.bins.first)
        XCTAssertEqual(bin.date, window.lowerBound.addingTimeInterval(25 * 60))
        XCTAssertNotNil(history.bin(near: window.lowerBound.addingTimeInterval(21 * 60)))
        XCTAssertNil(history.bin(near: window.lowerBound.addingTimeInterval(40 * 60)))
    }

    func testHistoryCountsEachDayOnceInASlot() throws {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        var pts = points(window: window, minute: 2, values: [100, 150, 150])
        // Day 1 has a second reading in the same slot; its two readings average to 150.
        let day1 = calendar.date(byAdding: .day, value: -1, to: window.lowerBound)!
        pts.append(AOGlucosePoint(date: day1.addingTimeInterval(7 * 60), mgdl: 200))
        pts.sort { $0.date < $1.date }
        let history = HomeHistory.build(points: pts, days: 3, window: window, calendar: calendar) { $0 }
        let bin = try XCTUnwrap(history.bins.first)
        // Values are 150, 150, 150, not 100, 200, 150, 150.
        XCTAssertEqual(bin.low, 150, accuracy: 1e-9)
        XCTAssertEqual(bin.high, 150, accuracy: 1e-9)
    }

    func testHistoryNeedsEnoughDaysPerSlot() {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        // Over 30 days a slot needs readings on at least 7 (a quarter) to be shown.
        let six = points(window: window, minute: 5, values: Array(repeating: 120, count: 6))
        XCTAssertTrue(HomeHistory.build(points: six, days: 30, window: window, calendar: calendar) { $0 }.bins.isEmpty)
        let seven = points(window: window, minute: 5, values: Array(repeating: 120, count: 7))
        XCTAssertEqual(HomeHistory.build(points: seven, days: 30, window: window, calendar: calendar) { $0 }.bins.count, 1)
        // Short periods still need at least 3.
        let two = points(window: window, minute: 5, values: [120, 120])
        XCTAssertTrue(HomeHistory.build(points: two, days: 4, window: window, calendar: calendar) { $0 }.bins.isEmpty)
    }

    func testHistoryIgnoresDaysBeyondPeriod() throws {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        // Days 1–3 at 100; day 4 at 300 is outside a 3-day period.
        let pts = points(window: window, minute: 5, values: [100, 100, 100, 300])
        let bin = try XCTUnwrap(HomeHistory.build(points: pts, days: 3, window: window, calendar: calendar) { $0 }.bins.first)
        XCTAssertEqual(bin.high, 100, accuracy: 1e-9)
    }

    func testHistoryConvertsUnits() throws {
        let window = date(2026, 12, 6, 6, 0)...date(2026, 12, 6, 12, 0)
        let pts = points(window: window, minute: 5, values: [180, 180, 180])
        let mmol: (Double) -> Double = { HKQuantity(unit: .milligramsPerDeciliter, doubleValue: $0).doubleValue(for: .millimolesPerLiter) }
        let bin = try XCTUnwrap(HomeHistory.build(points: pts, days: 3, window: window, calendar: calendar, convert: mmol).bins.first)
        XCTAssertEqual(bin.median, 9.99, accuracy: 0.02)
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
        // 95 − 20 → 75 → down to 60; 150 + 20 → 170 → up to 180.
        XCTAssertEqual(model.yDomain, 60...180)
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
        model.pan(byFraction: -10)        // far forward: stops at the end of the prediction
        XCTAssertEqual(model.start + model.span, HomeViewModel.maxFuture, accuracy: 1e-6)
        XCTAssertFalse(model.isNowHidden)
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
}
