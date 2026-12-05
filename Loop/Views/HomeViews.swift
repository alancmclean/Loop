//
//  HomeViews.swift
//  Loop
//
//  The redesigned home screen: a big glucose card, a 6-hour chart with past days behind
//  today's line, and stat tiles. Hosted in StatusTableViewController's rows; data arrives
//  through HomeViewModel.
//

import SwiftUI
import Charts
import HealthKit

// MARK: - Theme

enum HomeTheme {
    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) }
    }

    static let groundUI = dynamic(0xF4F6FB, 0x0E1016)
    static let cardUI = dynamic(0xFFFFFF, 0x1A1D26)
    static let inkUI = dynamic(0x12141C, 0xF4F6FB)
    static let coralUI = UIColor(hex: 0xF0533A)

    static let ground = Color(uiColor: groundUI)
    static let card = Color(uiColor: cardUI)
    static let ink = Color(uiColor: inkUI)
    static let muted = Color(uiColor: dynamic(0x5B6070, 0xA3A9BA))
    static let chipNeutral = Color(uiColor: dynamic(0xF0F2F7, 0x262A35))
    static let blue = Color(uiColor: dynamic(0x2F6BFF, 0x6B95FF))
    static let blueSoft = Color(uiColor: dynamic(0xEEF3FF, 0x1E2A4A))
    static let coral = Color(uiColor: coralUI)
    static let green = Color(uiColor: dynamic(0x0B9B72, 0x2FC896))
    static let greenSoft = Color(uiColor: dynamic(0xE6F6EF, 0x14302A))
    static let redText = Color(uiColor: dynamic(0xB0122E, 0xFF8A9C))
    static let prediction = Color(uiColor: dynamic(0x7F96D9, 0x7187C4))

    /// Today's line: saturated and bright so it sits clearly on top of the history.
    static let today = Color(uiColor: dynamic(0x1F5BFF, 0x5F9BFF))
    /// Past days: light but still legible against the card and the target band.
    static let history = Color(uiColor: dynamic(0x8A93A8, 0x8C95AB))
    /// The typical (median) day across the chosen period.
    static let historyMedian = Color(uiColor: dynamic(0x6B7489, 0xA9B1C4))
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - Type

/// One type scale for the home screen, in SF Pro (the system's own optical sizes and spacing).
///
/// Large numbers use proportional figures with slightly tightened tracking: tabular figures
/// spaced "1"s and other narrow digits too far apart at display sizes. Text sizes keep the
/// system's built-in tracking; only the display and value sizes get a small negative adjustment.
enum HomeType {
    enum Style {
        case display      // the big glucose number
        case trend        // the trend arrow next to it
        case value        // tile values
        case button       // action bar pills
        case body         // secondary lines
        case label        // chips, tile titles, legend
        case caption      // axis labels
    }

    static func size(_ style: Style) -> CGFloat {
        switch style {
        case .display: return 76
        case .trend: return 40
        case .value: return 22
        case .button: return 17
        case .body: return 15
        case .label: return 13
        case .caption: return 12
        }
    }

    static func weight(_ style: Style) -> Font.Weight {
        switch style {
        case .display: return .semibold
        case .trend: return .medium
        case .value, .button: return .semibold
        case .body: return .regular
        case .label, .caption: return .medium
        }
    }

    /// Extra tracking in points, on top of the system's own.
    static func tracking(_ style: Style) -> CGFloat {
        switch style {
        case .display: return -2.2
        case .value: return -0.4
        case .button: return -0.2
        case .trend, .body, .label, .caption: return 0
        }
    }

    static func font(_ style: Style) -> Font {
        .system(size: size(style), weight: weight(style))
    }

    static func uiFont(_ style: Style) -> UIFont {
        let w: UIFont.Weight
        switch weight(style) {
        case .semibold: w = .semibold
        case .medium: w = .medium
        case .bold: w = .bold
        default: w = .regular
        }
        return .systemFont(ofSize: size(style), weight: w)
    }
}

extension Text {
    func homeStyle(_ style: HomeType.Style) -> Text {
        font(HomeType.font(style)).tracking(HomeType.tracking(style))
    }
}

// MARK: - Model

struct HomeChartPoint: Identifiable, Equatable {
    var id: Date { date }
    let date: Date
    let value: Double
}

/// One continuous stretch of a day, on today's clock.
struct HomeHistoryTrace: Identifiable, Equatable {
    let id: String
    let points: [HomeChartPoint]
}

final class HomeViewModel: ObservableObject {
    static let historyDayOptions = [30, 60, 90]
    private static let historyDaysKey = "com.loopkit.Loop.Home.historyDays"

    // Glucose card
    @Published var currentGlucose: Double?
    @Published var glucoseDate: Date?
    @Published var trendSymbol: String?
    @Published var trendDescription: String?
    @Published var eventualDescription: String?

    // Chart
    @Published var glucose: [HomeChartPoint] = []
    @Published var predicted: [HomeChartPoint] = []
    @Published var targetRange: ClosedRange<Double>?
    @Published var history = HomeHistory.empty
    @Published var historyDays: Int = {
        let saved = UserDefaults.standard.integer(forKey: HomeViewModel.historyDaysKey)
        return HomeViewModel.historyDayOptions.contains(saved) ? saved : 30
    }() {
        didSet {
            guard historyDays != oldValue else { return }
            UserDefaults.standard.set(historyDays, forKey: Self.historyDaysKey)
            onHistoryDaysChange()
        }
    }

    // Tiles
    @Published var insulinOnBoard: String?
    @Published var carbsOnBoard: String?
    @Published var basalRate: String?
    /// Insulin delivered since midnight (basal + bolus).
    @Published var insulinToday: String?

    @Published var unit: HKUnit = .milligramsPerDeciliter

    var onChartTap: () -> Void = {}
    var onInsulinTap: () -> Void = {}
    var onCarbsTap: () -> Void = {}
    var onHistoryDaysChange: () -> Void = {}
    /// True while a finger is scrubbing the chart (the screen stops scrolling meanwhile).
    var onScrubbingChange: (Bool) -> Void = { _ in }

    func format(_ value: Double) -> String {
        if unit == .milligramsPerDeciliter {
            return String(Int(value.rounded()))
        }
        return String(format: "%.1f", value)
    }

    var unitLabel: String {
        unit == .milligramsPerDeciliter ? "mg/dL" : "mmol/L"
    }

    static func chartWindow(now: Date = Date()) -> ClosedRange<Date> {
        now.addingTimeInterval(-3 * 3600)...now.addingTimeInterval(3 * 3600)
    }

    var chartWindow: ClosedRange<Date> { Self.chartWindow() }

    /// Fits today, the prediction and the target, plus the middle 80% of past readings, so a
    /// handful of extreme past days don't flatten today's line.
    var yDomain: ClosedRange<Double> {
        let mgdl = unit == .milligramsPerDeciliter
        let window = chartWindow
        let values = (glucose + predicted).filter { window.contains($0.date) }.map(\.value)
            + [targetRange?.lowerBound, targetRange?.upperBound, history.band?.lowerBound, history.band?.upperBound].compactMap { $0 }
        let step = mgdl ? 20.0 : 1.0
        let lo = ((values.min() ?? (mgdl ? 70 : 4)) - step) / step
        let hi = ((values.max() ?? (mgdl ? 180 : 10)) + step) / step
        return max(0, lo.rounded(.down) * step)...(hi.rounded(.up) * step)
    }

    /// Today's readings, split wherever the sensor had a gap so the line doesn't bridge it.
    var todaySegments: [HomeHistoryTrace] {
        let window = chartWindow
        var segments: [HomeHistoryTrace] = []
        var current: [HomeChartPoint] = []
        for p in glucose.filter({ window.contains($0.date) }).sorted(by: { $0.date < $1.date }) {
            if let last = current.last, p.date.timeIntervalSince(last.date) > 15 * 60 {
                segments.append(HomeHistoryTrace(id: "today-\(segments.count)", points: current))
                current = []
            }
            current.append(p)
        }
        if !current.isEmpty { segments.append(HomeHistoryTrace(id: "today-\(segments.count)", points: current)) }
        return segments
    }
}

// MARK: - History

/// What past days looked like in one 10-minute slot: the median and the middle 80%.
struct HomeHistoryBin: Equatable {
    let date: Date
    let low: Double
    let median: Double
    let high: Double
}

/// Past days shaped for the chart: one trace per continuous stretch of each day (moved onto
/// today's clock, in 10-minute averages), per-slot spread (median and middle 80%), and the
/// overall middle-80% band used to size the y axis.
struct HomeHistory: Equatable {
    var days: Int
    var traces: [HomeHistoryTrace]
    var bins: [HomeHistoryBin]
    var band: ClosedRange<Double>?

    static let empty = HomeHistory(days: 0, traces: [], bins: [], band: nil)

    /// The typical (median) day.
    var median: [HomeChartPoint] { bins.map { HomeChartPoint(date: $0.date, value: $0.median) } }

    /// The slot covering `date`, if enough past days had readings then.
    func bin(near date: Date) -> HomeHistoryBin? {
        guard let nearest = bins.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }),
              abs(nearest.date.timeIntervalSince(date)) <= HomeHistory.binLength / 2 + 1 else { return nil }
        return nearest
    }

    static let binLength: TimeInterval = 10 * 60

    /// - Parameters:
    ///   - points: Past readings in mg/dL, sorted by date.
    ///   - convert: mg/dL to the display unit.
    static func build(points: [AOGlucosePoint], days: Int, window: ClosedRange<Date>,
                      calendar: Calendar = .current, convert: (Double) -> Double) -> HomeHistory {
        guard !points.isEmpty, days > 0 else { return HomeHistory(days: days, traces: [], bins: [], band: nil) }
        let span = window.upperBound.timeIntervalSince(window.lowerBound)
        let binCount = Int((span / binLength).rounded(.up))
        var traces: [HomeHistoryTrace] = []
        var perBin = [[Double]](repeating: [], count: binCount)
        var all: [Double] = []

        for k in 1...days {
            guard let start = calendar.date(byAdding: .day, value: -k, to: window.lowerBound) else { continue }
            let end = start.addingTimeInterval(span)
            var sums = [Double](repeating: 0, count: binCount)
            var counts = [Int](repeating: 0, count: binCount)
            var i = firstIndex(in: points, atOrAfter: start)
            while i < points.count, points[i].date < end {
                let b = Int(points[i].date.timeIntervalSince(start) / binLength)
                if b >= 0 && b < binCount {
                    sums[b] += points[i].mgdl
                    counts[b] += 1
                }
                i += 1
            }

            var segment: [HomeChartPoint] = []
            var segmentIndex = 0
            func flush() {
                if segment.count > 1 { traces.append(HomeHistoryTrace(id: "d\(k)-\(segmentIndex)", points: segment)) }
                segment = []
                segmentIndex += 1
            }
            for b in 0..<binCount {
                guard counts[b] > 0 else {
                    if !segment.isEmpty { flush() }
                    continue
                }
                let value = convert(sums[b] / Double(counts[b]))
                segment.append(HomeChartPoint(date: window.lowerBound.addingTimeInterval((Double(b) + 0.5) * binLength), value: value))
                perBin[b].append(value)
                all.append(value)
            }
            flush()
        }

        let minDays = max(3, days / 4)
        let bins: [HomeHistoryBin] = perBin.enumerated().compactMap { b, values in
            guard values.count >= minDays else { return nil }
            return HomeHistoryBin(date: window.lowerBound.addingTimeInterval((Double(b) + 0.5) * binLength),
                                  low: percentile(values, 0.1), median: percentile(values, 0.5), high: percentile(values, 0.9))
        }
        let band = all.count >= 20 ? percentile(all, 0.1)...percentile(all, 0.9) : nil
        return HomeHistory(days: days, traces: traces, bins: bins, band: band)
    }

    private static func firstIndex(in points: [AOGlucosePoint], atOrAfter date: Date) -> Int {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        let pos = p * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down)), upper = Int(pos.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (pos - Double(lower))
    }
}

/// Reads past glucose from Apple Health (Loop only keeps 7 days on the phone) and caches the
/// longest period once per day, so switching between 30, 60 and 90 days is instant.
final class HomeGlucoseHistoryLoader {
    private let reader: AOHealthHistoryReader
    private var cache: (dayStart: Date, points: [AOGlucosePoint])?
    private var fetching = false
    private var pending: (() -> Void)?
    private let maxDays = HomeViewModel.historyDayOptions.max() ?? 90
    private let queue = DispatchQueue(label: "com.loopkit.Loop.HomeHistory", qos: .userInitiated)

    init(healthStore: HKHealthStore) {
        reader = AOHealthHistoryReader(healthStore: healthStore)
    }

    /// Calls back on the main queue. Cheap after the first read of the day; safe to call on every refresh.
    func load(days: Int, unit: HKUnit, completion: @escaping (Int, HomeHistory) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let calendar = Calendar.current
        let dayStart = calendar.startOfDay(for: Date())

        guard let cache = cache, cache.dayStart == dayStart else {
            pending = { [weak self] in self?.load(days: days, unit: unit, completion: completion) }
            fetch(dayStart: dayStart)
            return
        }

        let points = cache.points
        let window = HomeViewModel.chartWindow()
        queue.async {
            let history = HomeHistory.build(points: points, days: days, window: window, calendar: calendar) { mgdl in
                unit == .milligramsPerDeciliter ? mgdl : HKQuantity(unit: .milligramsPerDeciliter, doubleValue: mgdl).doubleValue(for: unit)
            }
            DispatchQueue.main.async { completion(days, history) }
        }
    }

    private func fetch(dayStart: Date) {
        guard !fetching else { return }
        fetching = true
        let start = Calendar.current.date(byAdding: .day, value: -(maxDays + 1), to: dayStart) ?? dayStart
        let reader = self.reader
        Task {
            // Up to the start of today: today's line comes from Loop's own store.
            let points = try? await reader.glucose(start: start, end: dayStart)
            DispatchQueue.main.async {
                self.fetching = false
                // A failed read (Health is unreadable while the phone is locked) is retried on the next refresh.
                guard let points = points else { return }
                self.cache = (dayStart, points)
                let next = self.pending
                self.pending = nil
                next?()
            }
        }
    }
}

// MARK: - Glucose card

struct HomeHeroView: View {
    @ObservedObject var model: HomeViewModel

    private var greeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        switch hour {
        case 5..<12: return NSLocalizedString("Good morning", comment: "Home greeting")
        case 12..<17: return NSLocalizedString("Good afternoon", comment: "Home greeting")
        case 17..<22: return NSLocalizedString("Good evening", comment: "Home greeting")
        default: return NSLocalizedString("Hello, night owl", comment: "Home greeting")
        }
    }

    private var isStale: Bool {
        guard let date = model.glucoseDate else { return true }
        return Date().timeIntervalSince(date) > 15 * 60
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(greeting)
                .homeStyle(.label)
                .foregroundColor(HomeTheme.muted)

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(model.currentGlucose.map(model.format) ?? "--")
                    .homeStyle(.display)
                    .foregroundColor(isStale ? HomeTheme.muted : HomeTheme.ink)
                    .contentTransition(.numericText())
                if let trend = model.trendSymbol, !isStale {
                    Text(trend)
                        .homeStyle(.trend)
                        .foregroundColor(HomeTheme.today)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityValue)

            HStack(spacing: 6) {
                Text(model.unitLabel)
                if let date = model.glucoseDate {
                    Text("·")
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(ageText(date))
                            .foregroundColor(isStale ? HomeTheme.redText : HomeTheme.muted)
                    }
                }
            }
            .font(HomeType.font(.body))
            .foregroundColor(HomeTheme.muted)

            if let eventual = model.eventualDescription {
                Text(String(format: NSLocalizedString("Heading to %@", comment: "Home eventual glucose chip (1: value with unit)"), eventual))
                    .homeStyle(.label)
                    .foregroundColor(HomeTheme.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(HomeTheme.chipNeutral))
                    .padding(.top, 14)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(HomeTheme.card)
                .shadow(color: HomeTheme.blue.opacity(0.08), radius: 16, y: 8)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private var accessibilityValue: String {
        guard let value = model.currentGlucose else { return NSLocalizedString("No glucose reading", comment: "") }
        var text = "\(model.format(value)) \(model.unitLabel)"
        if let trend = model.trendDescription, !isStale { text += ", " + trend }
        return text
    }

    private func ageText(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date) / 60)
        if minutes < 1 { return NSLocalizedString("Just now", comment: "Glucose age") }
        return String(format: NSLocalizedString("%d min ago", comment: "Glucose age (1: minutes)"), minutes)
    }
}

// MARK: - Chart

struct HomeGlucoseChartView: View {
    @ObservedObject var model: HomeViewModel

    /// Where the finger is while scrubbing; nil otherwise.
    @State private var scrubDate: Date?
    @State private var scrubbing = false
    /// Resets itself if the system cancels the gesture, so scrubbing can never get stuck on.
    @GestureState private var pressActive = false

    /// What the chart says at one moment: your reading (or Loop's prediction, ahead of now)
    /// and what past days usually did then.
    struct Readout: Equatable {
        let date: Date
        let value: Double?
        let isPrediction: Bool
        let usual: HomeHistoryBin?
    }

    private func readout(at date: Date, now: Date) -> Readout {
        let source = date > now ? model.predicted : model.glucose
        let nearest = source.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
        let hit = nearest.flatMap { abs($0.date.timeIntervalSince(date)) <= 8 * 60 ? $0 : nil }
        let snapped = hit?.date ?? date
        return Readout(date: snapped, value: hit?.value, isPrediction: date > now && hit != nil, usual: model.history.bin(near: snapped))
    }

    /// Each past day is faint on its own; together they show the usual shape.
    private var historyOpacity: Double {
        switch model.history.days {
        case ..<45: return 0.32
        case ..<75: return 0.24
        default: return 0.19
        }
    }

    var body: some View {
        let window = model.chartWindow
        let now = Date()
        let latest = model.glucose.filter { window.contains($0.date) }.max { $0.date < $1.date }
        let scrub = scrubDate.map { readout(at: $0, now: now) }
        VStack(alignment: .leading, spacing: 10) {
            Chart {
                if let range = model.targetRange {
                    RectangleMark(xStart: .value("Start", window.lowerBound),
                                  xEnd: .value("End", window.upperBound),
                                  yStart: .value("Low", range.lowerBound),
                                  yEnd: .value("High", range.upperBound))
                        .foregroundStyle(HomeTheme.greenSoft)
                }

                ForEach(model.history.traces) { trace in
                    ForEach(trace.points) { p in
                        LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", trace.id))
                            .foregroundStyle(HomeTheme.history.opacity(historyOpacity))
                            .lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                            .interpolationMethod(.catmullRom)
                    }
                }

                ForEach(model.history.median) { p in
                    LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", "Typical"))
                        .foregroundStyle(HomeTheme.historyMedian)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.catmullRom)
                }

                RuleMark(x: .value("Now", now))
                    .foregroundStyle(HomeTheme.muted.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))

                ForEach(model.predicted.filter { window.contains($0.date) }) { p in
                    LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", "Prediction"))
                        .foregroundStyle(HomeTheme.prediction)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1, 6]))
                }

                ForEach(model.todaySegments) { segment in
                    ForEach(segment.points) { p in
                        LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", segment.id))
                            .foregroundStyle(HomeTheme.today)
                            .lineStyle(StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                            .interpolationMethod(.catmullRom)
                    }
                }

                if let latest = latest, scrub == nil {
                    PointMark(x: .value("Time", latest.date), y: .value("Glucose", latest.value))
                        .foregroundStyle(HomeTheme.today.opacity(0.22))
                        .symbolSize(280)
                    PointMark(x: .value("Time", latest.date), y: .value("Glucose", latest.value))
                        .foregroundStyle(HomeTheme.today)
                        .symbolSize(70)
                }

                if let scrub = scrub {
                    RuleMark(x: .value("Selected", scrub.date))
                        .foregroundStyle(HomeTheme.ink.opacity(0.4))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    if let usual = scrub.usual {
                        PointMark(x: .value("Time", scrub.date), y: .value("Glucose", usual.median))
                            .foregroundStyle(HomeTheme.historyMedian)
                            .symbolSize(40)
                    }
                    if let value = scrub.value {
                        PointMark(x: .value("Time", scrub.date), y: .value("Glucose", value))
                            .foregroundStyle(HomeTheme.card)
                            .symbolSize(200)
                        PointMark(x: .value("Time", scrub.date), y: .value("Glucose", value))
                            .foregroundStyle(scrub.isPrediction ? HomeTheme.prediction : HomeTheme.today)
                            .symbolSize(90)
                    }
                }
            }
            .chartXScale(domain: window)
            .chartYScale(domain: model.yDomain)
            .chartPlotStyle { $0.clipped() }
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisValueLabel(format: .dateTime.hour())
                        .font(HomeType.font(.caption))
                        .foregroundStyle(HomeTheme.muted)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(HomeTheme.muted.opacity(0.12))
                    AxisValueLabel()
                        .font(HomeType.font(.caption))
                        .foregroundStyle(HomeTheme.muted)
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    let plot = proxy.plotFrame.map { geo[$0] } ?? geo.frame(in: .local)
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .gesture(scrubGesture(proxy: proxy, plot: plot, window: window))
                        if let scrub = scrub, let x = proxy.position(forX: scrub.date) {
                            let width: CGFloat = 156
                            readoutBubble(scrub)
                                .frame(width: width, alignment: .leading)
                                .offset(x: min(max(plot.minX + x - width / 2, plot.minX), plot.maxX - width),
                                        y: plot.minY + 2)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: scrub?.date)
            .sensoryFeedback(.impact(weight: .light), trigger: scrubbing) { _, started in started }
            .onChange(of: pressActive) { _, active in
                if !active { endScrub() }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(String(format: NSLocalizedString("Glucose chart: today over the past %d days. Opens the prediction details.", comment: "Home chart accessibility label (1: number of days)"), model.historyDays))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.onChartTap() }

            HStack(spacing: 14) {
                legend(color: HomeTheme.today, height: 3, text: NSLocalizedString("Today", comment: "Home chart legend: today's line"))
                legend(color: HomeTheme.historyMedian, height: 2, text: NSLocalizedString("Typical", comment: "Home chart legend: median of past days"))
                Spacer(minLength: 4)
                periodPicker
            }
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(HomeTheme.card))
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    /// Press and hold, then drag, to scrub; a quick tap still opens the prediction details.
    /// A plain swipe isn't captured, so it scrolls the screen as usual.
    private func scrubGesture(proxy: ChartProxy, plot: CGRect, window: ClosedRange<Date>) -> some Gesture {
        LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .updating($pressActive) { value, state, _ in
                if case .second(true, _) = value { state = true }
            }
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                if !scrubbing {
                    scrubbing = true
                    model.onScrubbingChange(true)
                }
                if let drag = drag {
                    let x = min(max(drag.location.x - plot.minX, 0), plot.width)
                    if let date: Date = proxy.value(atX: x) {
                        scrubDate = min(max(date, window.lowerBound), window.upperBound)
                    }
                }
            }
            .onEnded { _ in endScrub() }
            .exclusively(before: TapGesture().onEnded { model.onChartTap() })
    }

    private func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        scrubDate = nil
        model.onScrubbingChange(false)
    }

    private func readoutBubble(_ r: Readout) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(r.value.map(model.format) ?? "--")
                    .homeStyle(.value)
                    .foregroundColor(r.isPrediction ? HomeTheme.prediction : HomeTheme.ink)
                Text(model.unitLabel)
                    .homeStyle(.caption)
                    .foregroundColor(HomeTheme.muted)
            }
            Text(r.isPrediction
                 ? String(format: NSLocalizedString("Predicted · %@", comment: "Chart scrub readout: predicted value (1: time)"), r.date.formatted(date: .omitted, time: .shortened))
                 : r.date.formatted(date: .omitted, time: .shortened))
                .homeStyle(.caption)
                .foregroundColor(HomeTheme.muted)
            if let usual = r.usual {
                Text(String(format: NSLocalizedString("Typical %@ · %@–%@", comment: "Chart scrub readout: past days' median and middle-80% range (1: median, 2: low, 3: high)"),
                            model.format(usual.median), model.format(usual.low), model.format(usual.high)))
                    .homeStyle(.caption)
                    .foregroundColor(HomeTheme.historyMedian)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(HomeTheme.card)
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 3)
        )
    }

    private func legend(color: Color, height: CGFloat, text: String) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 14, height: height)
            Text(text).homeStyle(.label).foregroundColor(HomeTheme.muted)
        }
        .accessibilityElement(children: .combine)
    }

    private var periodPicker: some View {
        HStack(spacing: 2) {
            ForEach(HomeViewModel.historyDayOptions, id: \.self) { days in
                let selected = model.historyDays == days
                Button {
                    model.historyDays = days
                } label: {
                    Text(String(format: NSLocalizedString("%dd", comment: "Home chart period option, short (1: days)"), days))
                        .homeStyle(.label)
                        .foregroundColor(selected ? HomeTheme.card : HomeTheme.muted)
                        .frame(width: 42, height: 28)
                        .background(Capsule().fill(selected ? HomeTheme.ink : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: NSLocalizedString("Past %d days", comment: "Home chart period option, spoken (1: days)"), days))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(HomeTheme.chipNeutral))
    }
}

// MARK: - Tiles

struct HomeStatsView: View {
    @ObservedObject var model: HomeViewModel

    var body: some View {
        Grid(horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                tile(NSLocalizedString("Insulin today", comment: "Home tile title: total insulin delivered since midnight"), model.insulinToday, action: model.onInsulinTap)
                tile(NSLocalizedString("Insulin active", comment: "Home tile title"), model.insulinOnBoard, action: model.onInsulinTap)
            }
            GridRow {
                tile(NSLocalizedString("Carbs active", comment: "Home tile title"), model.carbsOnBoard, action: model.onCarbsTap)
                tile(NSLocalizedString("Basal now", comment: "Home tile title"), model.basalRate, action: model.onInsulinTap)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func tile(_ title: String, _ value: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .homeStyle(.label)
                    .foregroundColor(HomeTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(value ?? "--")
                    .homeStyle(.value)
                    .foregroundColor(HomeTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
        }
        .buttonStyle(.plain)
    }
}
