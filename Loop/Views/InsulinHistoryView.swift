//
//  InsulinHistoryView.swift
//  Loop
//
//  Insulin through the day as a cumulative line: today against your past days (bands), a
//  projection for the rest of today from your own history, and an optional daily goal.
//  Same design language as the home screen (HomeTheme, HomeType, HomeLayout).
//

import SwiftUI
import Charts
import HealthKit
import LoopKit

// MARK: - Goal

enum InsulinGoal {
    /// Daily insulin goal in units; 0 means off. Set in Settings.
    static let key = "com.loopkit.Loop.dailyInsulinGoal"
    static let lastKey = "com.loopkit.Loop.dailyInsulinGoal.last"
}

// MARK: - Summary

/// Cumulative insulin by time of day, per 10-minute slot.
struct InsulinHistorySummary: Equatable {
    struct Bin: Equatable {
        let date: Date          // on today's clock
        let low: Double         // 10th percentile of past days' running totals
        let lowerQuartile: Double
        let median: Double
        let upperQuartile: Double
        let high: Double        // 90th percentile
    }

    var days: Int
    var dayCount: Int                    // past days with data in the period
    var bins: [Bin]
    var today: [HomeChartPoint]          // running total since midnight, up to now
    var projected: [HomeChartPoint]      // from now to midnight
    var todayTotal: Double
    var projectedTotal: Double?
    var typicalTotal: Double?            // median full-day total
    var weekAverage: Double?             // mean of the last 7 days with data
    var dayTotals: [Double]              // each past day's total, for days-under-goal

    static let binLength: TimeInterval = 10 * 60

    /// Past days with data whose total was at or under `goal`.
    func daysAtOrUnder(_ goal: Double) -> Int {
        dayTotals.filter { $0 <= goal }.count
    }

    struct Dose {
        let start: Date
        let end: Date
        let units: Double
    }

    /// Adds `dose` to per-slot totals, spread evenly over its duration.
    private static func spread(_ dose: Dose, into slots: inout [Double], dayStart: Date, limit: Date? = nil) {
        let end = min(dose.end, limit ?? dose.end)
        let duration = dose.end.timeIntervalSince(dose.start)
        if duration <= 0 {
            let b = Int(dose.start.timeIntervalSince(dayStart) / binLength)
            if b >= 0 && b < slots.count && (limit == nil || dose.start <= limit!) { slots[b] += dose.units }
            return
        }
        var t = max(dose.start, dayStart)
        let dayEnd = dayStart.addingTimeInterval(Double(slots.count) * binLength)
        while t < end && t < dayEnd {
            let b = Int(t.timeIntervalSince(dayStart) / binLength)
            let slotEnd = dayStart.addingTimeInterval(Double(b + 1) * binLength)
            let segmentEnd = min(slotEnd, end, dayEnd)
            if b >= 0 && b < slots.count {
                slots[b] += dose.units * segmentEnd.timeIntervalSince(t) / duration
            }
            t = segmentEnd
        }
    }

    private static func running(_ slots: [Double]) -> [Double] {
        var total = 0.0
        return slots.map { total += $0; return total }
    }

    /// - Parameters:
    ///   - past: Past insulin (basal and bolus) from Health, any order.
    ///   - today: Today's insulin from Loop's own records.
    static func build(past: [Dose], today: [Dose], days: Int, now: Date, calendar: Calendar = .current) -> InsulinHistorySummary {
        let dayStart = calendar.startOfDay(for: now)
        let binCount = 24 * 6
        func clock(_ b: Int) -> Date { dayStart.addingTimeInterval(Double(b + 1) * binLength) }

        // Past days, each as running totals at the end of every slot.
        var curves: [(day: Int, running: [Double])] = []
        for k in 1...days {
            guard let start = calendar.date(byAdding: .day, value: -k, to: dayStart) else { continue }
            let end = start.addingTimeInterval(Double(binCount) * binLength)
            var slots = [Double](repeating: 0, count: binCount)
            for dose in past where dose.end > start && dose.start < end {
                spread(dose, into: &slots, dayStart: start)
            }
            let r = running(slots)
            if (r.last ?? 0) > 0 { curves.append((k, r)) }
        }

        // Today so far.
        var todaySlots = [Double](repeating: 0, count: binCount)
        for dose in today where dose.end > dayStart && dose.start < now {
            spread(dose, into: &todaySlots, dayStart: dayStart, limit: now)
        }
        let todayRunning = running(todaySlots)
        let nowBin = min(binCount - 1, max(0, Int(now.timeIntervalSince(dayStart) / binLength)))
        let todayTotal = todayRunning[nowBin]
        var todayPoints = [HomeChartPoint(date: dayStart, value: 0)]
        todayPoints += (0..<nowBin).map { HomeChartPoint(date: clock($0), value: todayRunning[$0]) }
        todayPoints.append(HomeChartPoint(date: now, value: todayTotal))

        let enough = curves.count >= 5
        let bins: [Bin] = enough ? (0..<binCount).map { b in
            let values = curves.map { $0.running[b] }.sorted()
            return Bin(date: clock(b), low: percentile(values, 0.1), lowerQuartile: percentile(values, 0.25),
                       median: percentile(values, 0.5), upperQuartile: percentile(values, 0.75), high: percentile(values, 0.9))
        } : []

        // Projection: today so far plus what your past days usually added from this time on.
        var projected: [HomeChartPoint] = []
        var projectedTotal: Double?
        if enough {
            let elapsed = now.timeIntervalSince(dayStart)
            func runningAt(_ r: [Double]) -> Double {
                // Running total at `now` on that day, interpolated within the slot.
                let b = Int(elapsed / binLength)
                let before = b == 0 ? 0 : r[min(b - 1, binCount - 1)]
                let after = r[min(b, binCount - 1)]
                return before + (after - before) * (elapsed - Double(b) * binLength) / binLength
            }
            let atNow = curves.map { runningAt($0.running) }
            projected.append(HomeChartPoint(date: now, value: todayTotal))
            for b in nowBin..<binCount {
                let added = zip(curves, atNow).map { max(0, $0.running[b] - $1) }.sorted()
                projected.append(HomeChartPoint(date: clock(b), value: todayTotal + percentile(added, 0.5)))
            }
            projectedTotal = projected.last?.value
        }

        let totals = curves.map { $0.running.last ?? 0 }
        let recent = curves.filter { $0.day <= 7 }.map { $0.running.last ?? 0 }
        return InsulinHistorySummary(
            days: days,
            dayCount: curves.count,
            bins: bins,
            today: todayPoints,
            projected: projected,
            todayTotal: todayTotal,
            projectedTotal: projectedTotal,
            typicalTotal: enough ? percentile(totals.sorted(), 0.5) : nil,
            weekAverage: recent.isEmpty ? nil : recent.reduce(0, +) / Double(recent.count),
            dayTotals: totals)
    }

    /// `sorted` must be sorted ascending and non-empty.
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        let pos = p * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down)), upper = Int(pos.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (pos - Double(lower))
    }
}

// MARK: - Model

final class InsulinHistoryViewModel: ObservableObject {
    private static let daysKey = "com.loopkit.Loop.InsulinHistory.days"

    @Published var summary: InsulinHistorySummary?
    @Published var days: Int = {
        let saved = UserDefaults.standard.integer(forKey: InsulinHistoryViewModel.daysKey)
        return HomeViewModel.historyDayOptions.contains(saved) ? saved : 30
    }() {
        didSet {
            guard days != oldValue else { return }
            UserDefaults.standard.set(days, forKey: Self.daysKey)
            rebuild()
        }
    }

    private let reader: AOHealthHistoryReader
    private let doseStore: DoseStore
    private var past: (dayStart: Date, doses: [InsulinHistorySummary.Dose])?
    private var today: [InsulinHistorySummary.Dose] = []
    private let queue = DispatchQueue(label: "com.loopkit.Loop.InsulinHistory", qos: .userInitiated)

    init(healthStore: HKHealthStore, doseStore: DoseStore) {
        self.reader = AOHealthHistoryReader(healthStore: healthStore)
        self.doseStore = doseStore
    }

    /// Reads today from Loop and past days from Health (once a day). Call when the screen opens.
    func load() {
        let now = Date()
        let dayStart = Calendar.current.startOfDay(for: now)
        let group = DispatchGroup()

        group.enter()
        doseStore.getNormalizedDoseEntries(start: dayStart, end: nil) { [weak self] result in
            if case .success(let entries) = result {
                let doses = entries.map { InsulinHistorySummary.Dose(start: $0.startDate, end: $0.endDate, units: $0.deliveredUnits ?? $0.programmedUnits) }
                DispatchQueue.main.async { self?.today = doses }
            }
            group.leave()
        }

        if past?.dayStart != dayStart {
            group.enter()
            let start = Calendar.current.date(byAdding: .day, value: -((HomeViewModel.historyDayOptions.max() ?? 90) + 1), to: dayStart) ?? dayStart
            let reader = self.reader
            Task {
                let doses = (try? await reader.insulin(start: start, end: dayStart)) ?? []
                DispatchQueue.main.async {
                    self.past = (dayStart, doses.map { InsulinHistorySummary.Dose(start: $0.start, end: $0.end, units: $0.units) })
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) { [weak self] in self?.rebuild() }
    }

    private func rebuild() {
        let past = self.past?.doses ?? []
        let today = self.today
        let days = self.days
        queue.async {
            let summary = InsulinHistorySummary.build(past: past, today: today, days: days, now: Date())
            DispatchQueue.main.async {
                guard self.days == days else { return }
                self.summary = summary
            }
        }
    }

    func format(_ units: Double) -> String {
        String(format: units < 100 ? "%.1f" : "%.0f", units)
    }
}

// MARK: - View

struct InsulinHistoryView: View {
    @ObservedObject var model: InsulinHistoryViewModel
    @AppStorage(InsulinGoal.key) private var goal: Double = 0

    private var goalValue: Double? { goal > 0 ? goal : nil }

    var body: some View {
        VStack(spacing: 0) {
            header
            legendRow
                .padding(.top, 14)
            chart
                .frame(maxHeight: .infinity)
                .padding(.top, 8)
                .padding(.bottom, 18)
            tiles
                .padding(.bottom, 12)
        }
        .background(HomeTheme.ground.ignoresSafeArea())
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text(model.summary.map { model.format($0.todayTotal) } ?? "--")
                    .homeStyle(.display)
                    .foregroundColor(HomeTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                VStack(alignment: .leading, spacing: 0) {
                    Text("U").homeStyle(.label).foregroundColor(HomeTheme.muted)
                    Text(NSLocalizedString("so far today", comment: "Insulin screen: label under today's total"))
                        .homeStyle(.label)
                        .foregroundColor(HomeTheme.muted)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 12)
            projectionPanel
                .frame(width: HomeLayout.pickerWidth)
                .frame(maxHeight: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, HomeLayout.edge)
        .padding(.vertical, 10)
    }

    private var projectionPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(NSLocalizedString("Projected today", comment: "Insulin screen: projected total for the day"))
                .homeStyle(.label)
                .foregroundColor(HomeTheme.muted)
            if let projected = model.summary?.projectedTotal {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(model.format(projected)).homeStyle(.value).foregroundColor(HomeTheme.ink)
                    Text("U").homeStyle(.label).foregroundColor(HomeTheme.muted)
                }
                .padding(.top, 6)
                if let goal = goalValue {
                    let diff = projected - goal
                    Text(diff > 0
                         ? String(format: NSLocalizedString("%@ U over goal", comment: "Insulin screen: projected over goal (1: units)"), model.format(diff))
                         : String(format: NSLocalizedString("%@ U under goal", comment: "Insulin screen: projected under goal (1: units)"), model.format(-diff)))
                        .homeStyle(.caption)
                        .foregroundColor(diff > 0 ? HomeTheme.coral : HomeTheme.green)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.top, 2)
                }
            } else {
                Text(NSLocalizedString("Needs 5 days of history", comment: "Insulin screen: not enough data to project"))
                    .homeStyle(.caption)
                    .foregroundColor(HomeTheme.muted)
                    .padding(.top, 6)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(HomeTheme.chipNeutral))
    }

    // MARK: Legend and period

    private var legendRow: some View {
        HStack(spacing: 14) {
            swatch(HomeTheme.today, height: 3, text: NSLocalizedString("Today", comment: "Insulin chart legend"))
            HStack(spacing: 6) {
                Capsule()
                    .stroke(HomeTheme.prediction, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 4]))
                    .frame(width: 14, height: 2)
                Text(NSLocalizedString("Projected", comment: "Insulin chart legend")).homeStyle(.label).foregroundColor(HomeTheme.muted)
            }
            swatch(HomeTheme.historyMedian, height: 1.5, text: NSLocalizedString("Typical", comment: "Insulin chart legend"))
            Spacer(minLength: 4)
            periodPicker
        }
        .padding(.horizontal, HomeLayout.edge)
    }

    private func swatch(_ color: Color, height: CGFloat, text: String) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 14, height: height)
            Text(text).homeStyle(.label).foregroundColor(HomeTheme.muted).lineLimit(1)
        }
    }

    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach(HomeViewModel.historyDayOptions, id: \.self) { days in
                let selected = model.days == days
                Button {
                    model.days = days
                } label: {
                    Text(String(format: NSLocalizedString("%dd", comment: "Chart period option, short (1: days)"), days))
                        .homeStyle(.label)
                        .foregroundColor(selected ? HomeTheme.card : HomeTheme.muted)
                        .frame(width: 42, height: 28)
                        .background(Capsule().fill(selected ? HomeTheme.ink : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: NSLocalizedString("Past %d days", comment: "Chart period option, spoken (1: days)"), days))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(HomeTheme.chipNeutral))
    }

    // MARK: Chart

    private var dayWindow: ClosedRange<Date> {
        let start = Calendar.current.startOfDay(for: Date())
        return start...start.addingTimeInterval(24 * 3600)
    }

    private var yMax: Double {
        guard let s = model.summary else { return 40 }
        let values = [s.todayTotal, s.projectedTotal ?? 0, s.bins.last?.high ?? 0, goalValue ?? 0]
        return max(10, (values.max() ?? 10) * 1.12)
    }

    private var yTicks: [Double] {
        let top = yMax
        let step = [5.0, 10, 20, 25, 50, 100].first { top / $0 <= 4 } ?? 100
        return stride(from: step, to: top * 0.94, by: step).map { $0 }
    }

    private var xTicks: [Date] {
        let start = dayWindow.lowerBound
        return [4, 8, 12, 16, 20].map { start.addingTimeInterval(Double($0) * 3600) }
    }

    private var chart: some View {
        let s = model.summary
        let window = dayWindow
        return Chart {
            // Past days: middle 80% and middle half of the running total, and the median.
            ForEach(s?.bins ?? [], id: \.date) { bin in
                AreaMark(x: .value("Time", bin.date), yStart: .value("Low", bin.low), yEnd: .value("High", bin.high), series: .value("Band", "Outer"))
                    .foregroundStyle(HomeTheme.history.opacity(HomeGlucoseChartView.outerBandOpacity))
            }
            ForEach(s?.bins ?? [], id: \.date) { bin in
                AreaMark(x: .value("Time", bin.date), yStart: .value("Low", bin.lowerQuartile), yEnd: .value("High", bin.upperQuartile), series: .value("Band", "Inner"))
                    .foregroundStyle(HomeTheme.history.opacity(HomeGlucoseChartView.innerBandOpacity))
            }
            ForEach(s?.bins ?? [], id: \.date) { bin in
                LineMark(x: .value("Time", bin.date), y: .value("Units", bin.median), series: .value("Line", "Typical"))
                    .foregroundStyle(HomeTheme.historyMedian)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            }

            ForEach(yTicks, id: \.self) { value in
                RuleMark(y: .value("Grid", value))
                    .foregroundStyle(HomeTheme.muted.opacity(0.14))
                    .lineStyle(StrokeStyle(lineWidth: 0.5))
                    .annotation(position: .top, alignment: .leading, spacing: 1) {
                        Text(String(format: "%.0f U", value))
                            .homeStyle(.caption)
                            .foregroundColor(HomeTheme.muted)
                            .padding(.leading, HomeLayout.edge)
                    }
            }

            if let goal = goalValue {
                RuleMark(y: .value("Goal", goal))
                    .foregroundStyle(HomeTheme.coral)
                    .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .annotation(position: .top, alignment: .trailing, spacing: 2) {
                        Text(String(format: NSLocalizedString("Goal %@ U", comment: "Insulin chart: goal line label (1: units)"), model.format(goal)))
                            .homeStyle(.caption)
                            .foregroundColor(HomeTheme.coral)
                            .padding(.trailing, HomeLayout.edge)
                    }
            }

            RuleMark(x: .value("Now", Date()))
                .foregroundStyle(HomeTheme.muted.opacity(0.35))
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))

            ForEach(s?.projected ?? []) { p in
                LineMark(x: .value("Time", p.date), y: .value("Units", p.value), series: .value("Line", "Projected"))
                    .foregroundStyle(HomeTheme.prediction)
                    .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1, 6]))
            }

            ForEach(s?.today ?? []) { p in
                LineMark(x: .value("Time", p.date), y: .value("Units", p.value), series: .value("Line", "Today"))
                    .foregroundStyle(HomeTheme.today)
                    .lineStyle(StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
            }
            if let last = s?.today.last {
                PointMark(x: .value("Time", last.date), y: .value("Units", last.value))
                    .foregroundStyle(HomeTheme.today.opacity(0.22))
                    .symbolSize(280)
                PointMark(x: .value("Time", last.date), y: .value("Units", last.value))
                    .foregroundStyle(HomeTheme.today)
                    .symbolSize(70)
            }
        }
        .chartXScale(domain: window)
        .chartYScale(domain: 0...yMax)
        .chartPlotStyle { $0.clipped() }
        .chartLegend(.hidden)
        .chartYAxis(.hidden)
        .chartXAxis {
            AxisMarks(values: xTicks) { _ in
                AxisValueLabel(format: .dateTime.hour(), verticalSpacing: 3)
                    .font(HomeType.font(.caption))
                    .foregroundStyle(HomeTheme.muted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        guard let s = model.summary else { return NSLocalizedString("Insulin chart, loading", comment: "") }
        var text = String(format: NSLocalizedString("%@ units so far today", comment: ""), model.format(s.todayTotal))
        if let p = s.projectedTotal { text += ", " + String(format: NSLocalizedString("projected %@ units", comment: ""), model.format(p)) }
        if let g = goalValue { text += ", " + String(format: NSLocalizedString("goal %@ units", comment: ""), model.format(g)) }
        return text
    }

    // MARK: Tiles

    private var tiles: some View {
        let s = model.summary
        let units: (Double?) -> String? = { $0.map { model.format($0) + " U" } }
        let underGoal: String? = {
            guard let s = s, let goal = goalValue, !s.dayTotals.isEmpty else { return nil }
            let count = s.daysAtOrUnder(goal)
            return String(format: NSLocalizedString("%1$d of %2$d", comment: "Insulin tile: days under goal (1: count, 2: days with data)"), count, s.dayTotals.count)
        }()
        return Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                HomeTile(title: NSLocalizedString("Typical day", comment: "Insulin tile: median daily total"), value: units(s?.typicalTotal))
                HomeTile(title: NSLocalizedString("Last 7 days", comment: "Insulin tile: average daily total, last 7 days"), value: units(s?.weekAverage))
            }
            GridRow {
                HomeTile(title: NSLocalizedString("Daily goal", comment: "Insulin tile: goal set in Settings"),
                         value: goalValue.map { model.format($0) + " U" } ?? NSLocalizedString("Off", comment: "Insulin tile: no goal set"))
                HomeTile(title: NSLocalizedString("Days at or under goal", comment: "Insulin tile: days in the period at or under the goal"), value: underGoal)
            }
        }
        .padding(.horizontal, 16)
    }
}

// MARK: - Settings

/// Settings screen for the daily insulin goal shown on the insulin chart.
struct DailyInsulinGoalView: View {
    @AppStorage(InsulinGoal.key) private var goal: Double = 0
    @AppStorage(InsulinGoal.lastKey) private var lastGoal: Double = 40

    var body: some View {
        Form {
            Section {
                Toggle(NSLocalizedString("Daily insulin goal", comment: "Settings toggle: daily insulin goal"), isOn: Binding(
                    get: { goal > 0 },
                    set: { on in goal = on ? max(lastGoal, 5) : 0 }
                ))
                if goal > 0 {
                    Stepper(value: Binding(get: { goal }, set: { goal = $0; lastGoal = $0 }), in: 5...200, step: 0.5) {
                        HStack {
                            Text(NSLocalizedString("Goal", comment: "Settings: daily insulin goal amount"))
                            Spacer()
                            Text(String(format: NSLocalizedString("%.1f U a day", comment: "Settings: goal amount (1: units)"), goal))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            } footer: {
                Text(NSLocalizedString("Shown as a line on the insulin chart, with how today's projected total compares. Total insulin includes basal and boluses. This is for tracking only; it doesn't change dosing.", comment: "Settings footer: daily insulin goal"))
            }
        }
        .navigationTitle(NSLocalizedString("Daily Insulin Goal", comment: "Settings screen title"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
