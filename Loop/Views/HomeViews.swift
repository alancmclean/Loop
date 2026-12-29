//
//  HomeViews.swift
//  Loop
//
//  The redesigned home screen: a big glucose card, a 6-hour chart with past days behind
//  today's line, and stat tiles. Hosted in StatusTableViewController's rows; data arrives
//  through HomeViewModel.
//

import SwiftUI
import UIKit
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
    /// The Carbs button: deep enough for white text in both appearances.
    static let carbsUI = UIColor(hex: 0x0B9B72)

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
    /// Text on the green target band: darker than `green` in light mode so small type stays readable.
    static let greenInk = Color(uiColor: dynamic(0x08795A, 0x2FC896))
    static let redText = Color(uiColor: dynamic(0xB0122E, 0xFF8A9C))
    static let prediction = Color(uiColor: dynamic(0x7F96D9, 0x7187C4))

    /// Today's line: saturated and bright so it sits clearly on top of the history.
    static let today = Color(uiColor: dynamic(0x1F5BFF, 0x5F9BFF))
    /// Past days: light but still legible against the card and the target band.
    static let history = Color(uiColor: dynamic(0x8A93A8, 0x8C95AB))
    /// What usually happens next (the middle path from moments like now).
    static let historyMedian = Color(uiColor: dynamic(0x6B7489, 0xA9B1C4))
    /// Lines between rows of the stats table.
    static let separator = Color(uiColor: dynamic(0xE3E6EE, 0x2A2E3A))
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - Layout

enum HomeLayout {
    /// Screen-edge inset for text and controls (the chart itself runs edge to edge).
    static let edge: CGFloat = 22
    /// Width of the 30/60/90 picker; the bolus panel above matches it.
    static let pickerWidth: CGFloat = 3 * 42 + 2 * 2 + 2 * 2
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
        case value        // larger values (bolus panel)
        case rowTitle     // stats table: the name of each row
        case rowValue     // stats table: its value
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
        case .rowTitle, .rowValue: return 17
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
        case .value, .button, .rowValue: return .semibold
        case .rowTitle: return .regular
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
        case .rowValue: return -0.2
        case .trend, .body, .label, .caption, .rowTitle: return 0
        }
    }

    /// The glucose number uses SF Pro Rounded; everything else SF Pro.
    static func design(_ style: Style) -> Font.Design {
        style == .display ? .rounded : .default
    }

    static func font(_ style: Style) -> Font {
        .system(size: size(style), weight: weight(style), design: design(style))
    }

    static func uiFont(_ style: Style) -> UIFont {
        let w: UIFont.Weight
        switch weight(style) {
        case .semibold: w = .semibold
        case .medium: w = .medium
        case .bold: w = .bold
        default: w = .regular
        }
        let font = UIFont.systemFont(ofSize: size(style), weight: w)
        if design(style) == .rounded, let rounded = font.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: rounded, size: size(style))
        }
        return font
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
    /// Choices on the insulin history screen.
    static let historyDayOptions = [30, 60, 90]

    // Glucose card
    @Published var currentGlucose: Double?
    @Published var glucoseDate: Date?
    @Published var trendSymbol: String?
    @Published var trendDescription: String?

    // Bolus (shown beside the glucose number)
    @Published var bolus: HomeBolusState = .idle
    @Published var lastBolus: HomeLastBolus?

    // Chart
    @Published var glucose: [HomeChartPoint] = []
    @Published var predicted: [HomeChartPoint] = []
    @Published var targetRange: ClosedRange<Double>?
    /// What usually happened next from moments like now; nil until enough have matched.
    @Published var outcome: HomeOutcome?

    // Tiles
    @Published var insulinOnBoard: String?
    @Published var carbsOnBoard: String?
    @Published var basalRate: String?
    /// Insulin delivered since midnight (basal + bolus).
    @Published var insulinToday: String?
    /// Today so far against a typical day by the same time; nil until there's enough history.
    @Published var insulinComparison: HomeInsulinComparison?
    /// Insulin left in the pod or pump, and when it expires; nil until it's known.
    @Published var insulinSupply: HomeInsulinSupply?

    @Published var unit: HKUnit = .milligramsPerDeciliter

    var onInsulinTap: () -> Void = {}
    var onCarbsTap: () -> Void = {}
    /// Opens the pump's own screen.
    var onPumpTap: () -> Void = {}
    /// Tapped the bolus panel while delivering: the view controller asks to confirm, then cancels.
    /// (The confirmation can't be a SwiftUI dialog: those don't present from a hosted table cell.)
    var onCancelBolus: () -> Void = {}
    var onResumeInsulin: () -> Void = {}
    /// True while a finger is scrubbing the chart (the screen stops scrolling meanwhile).
    var onScrubbingChange: (Bool) -> Void = { _ in }

    func format(_ value: Double) -> String {
        if unit == .milligramsPerDeciliter {
            return String(Int(value.rounded()))
        }
        return String(format: "%.1f", value)
    }

    /// A chart y label: whole numbers without a decimal ("8", not "8.0", in mmol/L), so the
    /// labels read as quiet reference marks. Values that aren't whole keep one decimal.
    func formatTick(_ value: Double) -> String {
        if unit != .milligramsPerDeciliter, abs(value - value.rounded()) < 0.05 {
            return String(Int(value.rounded()))
        }
        return format(value)
    }

    private static let unitsFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = 1
        f.maximumFractionDigits = 2
        return f
    }()

    func formatUnits(_ units: Double) -> String {
        Self.unitsFormatter.string(from: NSNumber(value: units)) ?? String(format: "%.1f", units)
    }

    var unitLabel: String {
        unit == .milligramsPerDeciliter ? "mg/dL" : "mmol/L"
    }

    // MARK: Chart viewport (pinch to zoom, drag to move through time)

    /// How far back the chart can go (the glucose loaded for it) and ahead (the prediction).
    static let maxPast: TimeInterval = 24 * 3600
    static let maxFuture: TimeInterval = 6 * 3600
    static let spanRange: ClosedRange<TimeInterval> = 3600...(maxPast + maxFuture)
    static let defaultSpan: TimeInterval = 6 * 3600
    private static let spanKey = "com.loopkit.Loop.Home.chartSpan"

    /// How much time the chart shows across its width. Saved when a pinch ends.
    @Published private(set) var span: TimeInterval = {
        let saved = UserDefaults.standard.double(forKey: HomeViewModel.spanKey)
        return HomeViewModel.spanRange.contains(saved) ? saved : HomeViewModel.defaultSpan
    }()
    /// The chart's left edge relative to now (negative = in the past). Relative, so the chart
    /// keeps moving with time wherever you've scrolled to.
    @Published private(set) var start: TimeInterval = -HomeViewModel.defaultStart(for: HomeViewModel.defaultSpan)

    init() {
        start = -Self.defaultStart(for: span)
        observeLifecycle()
    }

    /// Where the left edge sits when "now" is in view: now in the middle, or with the whole
    /// prediction showing once zoomed out far enough.
    private static func defaultStart(for span: TimeInterval) -> TimeInterval {
        span - min(span / 2, maxFuture)
    }

    var chartWindow: ClosedRange<Date> {
        let now = Date()
        return now.addingTimeInterval(start)...now.addingTimeInterval(start + span)
    }

    /// The window plus a little either side, so lines run off the edges instead of stopping short.
    var drawWindow: ClosedRange<Date> {
        let w = chartWindow, pad = max(span * 0.05, 15 * 60)
        return w.lowerBound.addingTimeInterval(-pad)...w.upperBound.addingTimeInterval(pad)
    }

    /// True when the chart has been scrolled back so far that now is off screen.
    var isNowHidden: Bool { start + span < 0 }

    /// The default window (used for screenshots).
    static func chartWindow(now: Date = Date()) -> ClosedRange<Date> {
        now.addingTimeInterval(-defaultStart(for: defaultSpan))...now.addingTimeInterval(defaultSpan - defaultStart(for: defaultSpan))
    }

    /// Everything the chart can scroll across; past-day bands are built for all of it at once,
    /// so zooming and scrolling never wait on them.
    static func dataRange(now: Date = Date()) -> ClosedRange<Date> {
        now.addingTimeInterval(-maxPast)...now.addingTimeInterval(maxFuture)
    }

    /// The chart can scroll back 24 h, but not forward past the live position (now in the
    /// middle, or the whole prediction once zoomed out): beyond that there's nothing to see.
    func setViewport(start newStart: TimeInterval, span newSpan: TimeInterval) {
        let s = min(max(newSpan, Self.spanRange.lowerBound), Self.spanRange.upperBound)
        let st = min(max(newStart, -Self.maxPast), -Self.defaultStart(for: s))
        if s != span { span = s }
        if st != start { start = st }
    }

    /// Moves the chart by a fraction of its width (positive = drag right = back in time).
    func pan(byFraction fraction: Double) {
        setViewport(start: start - fraction * span, span: span)
    }

    /// Zooms by `scale` (>1 = in) keeping the moment under `fraction` of the width where it is,
    /// like zooming a photo around your fingers.
    func zoom(by scale: Double, aroundFraction fraction: Double) {
        guard scale > 0 else { return }
        let anchor = start + fraction * span
        let newSpan = min(max(span / scale, Self.spanRange.lowerBound), Self.spanRange.upperBound)
        setViewport(start: anchor - fraction * newSpan, span: newSpan)
    }

    /// Back to now, keeping the zoom.
    func showNow() {
        setViewport(start: -Self.defaultStart(for: span), span: span)
    }

    // MARK: Coming back to now

    /// How long the chart stays where you scrolled it, untouched, before it returns to now.
    static let returnToNowAfter: TimeInterval = 2 * 60
    /// When a finger last moved the chart; nil when it hasn't been moved since it last showed now.
    private(set) var lastMoved: Date?
    private var backgroundedAt: Date?
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// True when the chart sits anywhere other than its live position.
    var isAwayFromNow: Bool { start != -Self.defaultStart(for: span) }

    /// Called whenever a pan or pinch moves the chart.
    func noteMoved(at date: Date = Date()) {
        lastMoved = date
    }

    /// Scrolled into the past and left there, the chart would stay put for hours (it's anchored
    /// relative to now), so opening the app later showed last night instead of now. It returns
    /// to now once it's been left alone for a couple of minutes.
    func returnToNowIfIdle(now: Date = Date()) {
        guard isAwayFromNow else { lastMoved = nil; return }
        guard let moved = lastMoved else { showNow(); return }
        if now.timeIntervalSince(moved) >= Self.returnToNowAfter {
            showNow()
            lastMoved = nil
        }
    }

    /// Returns to now when the app comes back after being away for more than a moment
    /// (a quick switch to another app and back keeps your place).
    private func observeLifecycle() {
        let center = NotificationCenter.default
        lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.backgroundedAt = Date()
        })
        lifecycleObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            let away = self.backgroundedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            self.backgroundedAt = nil
            if away >= 60 {
                self.showNow()
                self.lastMoved = nil
            }
        })
    }

    deinit {
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func saveZoom() {
        UserDefaults.standard.set(span, forKey: Self.spanKey)
    }

    /// Fits today, the prediction and the target, plus the middle 80% of past readings, so a
    /// handful of extreme past days don't flatten today's line.
    var yDomain: ClosedRange<Double> {
        let mgdl = unit == .milligramsPerDeciliter
        let window = chartWindow
        let visibleBins = (outcome?.bins ?? []).filter { window.contains($0.date) }
        let values = (glucose + predicted).filter { window.contains($0.date) }.map(\.value)
            + visibleBins.map(\.low) + visibleBins.map(\.high)
            + [targetRange?.lowerBound, targetRange?.upperBound].compactMap { $0 }
        let step = mgdl ? 20.0 : 1.0
        // Room below for lows; only half a step above (rounded to half steps), so the
        // line isn't squeezed under empty space at the top.
        let half = step / 2
        let lo = ((values.min() ?? (mgdl ? 70 : 4)) - step) / step
        let hi = ((values.max() ?? (mgdl ? 180 : 10)) + half) / half
        return max(0, lo.rounded(.down) * step)...(hi.rounded(.up) * half)
    }

    /// Today's readings, split wherever the sensor had a gap so the line doesn't bridge it.
    var todaySegments: [HomeHistoryTrace] {
        let window = drawWindow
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

/// Insulin so far today against the median of recent days up to the same time of day.
struct HomeInsulinComparison: Equatable {
    let today: Double
    let typical: Double

    /// Whole-percent difference from typical (positive = more insulin than usual).
    var percent: Int { Int(((today / typical - 1) * 100).rounded()) }
    /// Within 10% counts as typical.
    var isTypical: Bool { abs(percent) < 10 }

    /// - Parameter days: Each past day's insulin from midnight to the same clock time as now.
    static func make(today: Double, days: [Double]) -> HomeInsulinComparison? {
        let usable = days.filter { $0 > 0 }.sorted()
        guard usable.count >= 5 else { return nil }
        let mid = usable.count / 2
        let typical = usable.count % 2 == 0 ? (usable[mid - 1] + usable[mid]) / 2 : usable[mid]
        // Early in the day the totals are too small for a percentage to mean much.
        guard typical >= 2 else { return nil }
        return HomeInsulinComparison(today: today, typical: typical)
    }
}

/// The insulin left in the pod (or pump), and how long the pod can still be used.
///
/// Pump drivers are plugins, and LoopKit has no common way to ask for an expiry, so this reads
/// the state the pod drivers save. If a driver ever renames a value the row shows "--"; it never
/// falls back to a guess.
struct HomeInsulinSupply: Equatable {
    enum Amount: Equatable {
        case units(Double)
        /// Omnipod pods only measure their last 50 U; before that all they report is "more than 50".
        case moreThan(Double)
        case noPod
        case unknown
    }

    var amount: Amount
    /// The end of the pod's rated wear.
    var expiresAt: Date? = nil
    /// When it stops delivering, some hours after it expires.
    var stopsAt: Date? = nil
    /// The pod has failed or been stopped, so there's nothing left to count down to.
    var isStopped = false
    /// At or below this many units, the amount is shown in red (your own low reservoir reminder, if set).
    var lowAt: Double = HomeInsulinSupply.defaultLowAt

    static let defaultLowAt = 10.0
    static let podMaxReading = 50.0
    /// Pods deliver for 80 hours: 72 rated, then 8 more.
    static let podGrace: TimeInterval = 8 * 3600
    /// Less than this left before it expires is shown in red.
    static let expiringSoon: TimeInterval = 6 * 3600
    /// How old another pump's last stored reservoir reading can be and still be shown.
    static let maxReadingAge: TimeInterval = 6 * 3600

    /// - Parameters:
    ///   - pumpIdentifier: The pump driver's plugin identifier.
    ///   - rawState: The state the driver saves.
    ///   - lastReading: The last reservoir reading Loop stored. Not used for Omnipod: nothing is
    ///     stored above 50 U, so with a new pod it would still be the end of the previous one.
    static func make(pumpIdentifier: String, rawState: [String: Any], lastReading: (units: Double, date: Date)?, now: Date = Date()) -> HomeInsulinSupply {
        if pumpIdentifier.hasPrefix("Omni") {
            let lowAt = rawState["lowReservoirReminderValue"] as? Double ?? defaultLowAt
            guard let pod = rawState["podState"] as? [String: Any] else {
                return HomeInsulinSupply(amount: .noPod, lowAt: lowAt)
            }
            let measurements = pod["lastInsulinMeasurements"] as? [String: Any]
            let amount: Amount
            if let units = measurements?["reservoirLevel"] as? Double {
                amount = units > podMaxReading ? .moreThan(podMaxReading) : .units(max(0, units))
            } else {
                amount = .unknown
            }
            // 9 and 10: activation timed out, or the pod isn't compatible.
            let failedSetup = (pod["setupProgress"] as? Int ?? 0) >= 9
            let stopped = failedSetup || pod["fault"] != nil || pod["deliveryStoppedAt"] != nil
            let expiresAt = stopped ? nil : pod["expiresAt"] as? Date
            return HomeInsulinSupply(amount: amount, expiresAt: expiresAt, stopsAt: expiresAt?.addingTimeInterval(podGrace),
                                     isStopped: stopped, lowAt: lowAt)
        }

        var supply = HomeInsulinSupply(amount: .unknown)
        if let reading = lastReading, now.timeIntervalSince(reading.date) <= maxReadingAge {
            supply.amount = .units(max(0, reading.units))
        }
        // Medtrum patches expire too.
        if rawState["patchSessionEnded"] as? Bool != true, let expiresAt = rawState["patchGracePeriodFrom"] as? Date {
            supply.expiresAt = expiresAt
            supply.stopsAt = rawState["patchExpiresAt"] as? Date
        }
        return supply
    }

    /// Rounded down, so it never shows more insulin than there is.
    var amountText: String? {
        switch amount {
        case .units(let units):
            // The small addition keeps e.g. 8.3, stored as 8.29999…, from becoming 8.2.
            let tenths = Int((units * 10 + 1e-6).rounded(.down))
            return units < 10
                ? String(format: NSLocalizedString("%.1f U", comment: "Home tile value: insulin units (1: units)"), Double(tenths) / 10)
                : String(format: NSLocalizedString("%d U", comment: "Home insulin left, whole units (1: units)"), tenths / 10)
        case .moreThan(let units):
            return String(format: NSLocalizedString("%d+ U", comment: "Home insulin left, more than the pod can measure (1: units)"), Int(units))
        case .noPod:
            return NSLocalizedString("No pod", comment: "Home insulin left: no pod is paired")
        case .unknown:
            return nil
        }
    }

    var isLow: Bool {
        if case .units(let units) = amount { return units <= lowAt }
        return false
    }

    /// "Expires in 1 d 14 h", then "Expired, 5 h left" until it stops.
    func expiryText(now: Date) -> String? {
        if isStopped { return NSLocalizedString("Pod stopped", comment: "Home insulin left badge: the pod failed or was stopped") }
        guard let expiresAt = expiresAt else { return nil }
        let left = expiresAt.timeIntervalSince(now)
        if left > 0 {
            return String(format: NSLocalizedString("Expires in %@", comment: "Home insulin left badge (1: time)"), Self.duration(left))
        }
        if let stopsAt = stopsAt, stopsAt > now {
            return String(format: NSLocalizedString("Expired, %@ left", comment: "Home insulin left badge: past its expiry but still delivering (1: time)"),
                          Self.duration(stopsAt.timeIntervalSince(now)))
        }
        return NSLocalizedString("Expired", comment: "Home insulin left badge")
    }

    func isExpiryUrgent(now: Date) -> Bool {
        isStopped || (expiresAt.map { $0.timeIntervalSince(now) < Self.expiringSoon } ?? false)
    }

    /// Rounded down: "2 d", "1 d 14 h", "5 h 20 min", "20 min".
    static func duration(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int(interval / 60))
        if minutes < 60 { return String(format: NSLocalizedString("%d min", comment: "Duration in minutes"), minutes) }
        let hours = minutes / 60
        if hours < 24 {
            let m = minutes % 60
            return m == 0 ? String(format: NSLocalizedString("%d h", comment: "Duration in hours"), hours)
                          : String(format: NSLocalizedString("%1$d h %2$d min", comment: "Duration in hours and minutes"), hours, m)
        }
        let h = hours % 24
        return h == 0 ? String(format: NSLocalizedString("%d d", comment: "Duration in days"), hours / 24)
                      : String(format: NSLocalizedString("%1$d d %2$d h", comment: "Duration in days and hours"), hours / 24, h)
    }
}

/// The bolus panel beside the glucose number.
enum HomeBolusState: Equatable {
    case idle
    case starting
    case delivering(delivered: Double, total: Double)
    case canceling
    /// Insulin delivery is suspended (tap to resume), or resuming.
    case suspended(resuming: Bool)
}

struct HomeLastBolus: Equatable {
    let units: Double
    let date: Date
}

// MARK: - Usually next

/// One step of a band: the median, the middle half and the middle 80%.
struct HomeHistoryBin: Equatable {
    let date: Date
    let low: Double      // 10th percentile
    let lowerQuartile: Double
    let median: Double
    let upperQuartile: Double
    let high: Double     // 90th percentile
}

/// What usually happened next, the last times you were where you are now: past moments at a
/// similar glucose, moving in a similar direction, with a similar amount of insulin active and
/// the same kind of activity, and the next few hours after each. Those hours include whatever
/// you did then (treating a low, a correction), so the line shows how you usually respond,
/// e.g. a low that's usually followed by a rebound high.
struct HomeOutcome: Equatable {
    /// How active you are around a moment (the adaptive layer's rules: a workout of 20+ minutes,
    /// from Health or detected from motion, and step counts).
    enum Activity: Int, Equatable {
        case still
        /// 1,000+ steps in the last 2 hours, or 3–12 hours after exercise.
        case moving
        /// Exercising, or within 3 hours after.
        case exercise
    }

    /// Where now is: the latest reading, how fast it's changing, insulin active and activity.
    struct Situation: Equatable {
        let date: Date
        let mgdl: Double
        /// mg/dL per minute, over about the last 15 minutes.
        let rate: Double
        /// Units of insulin on board (all delivered insulin, basal included); nil if unknown.
        var iob: Double? = nil
        var activity: Activity = .still
    }

    /// What the past moments were matched on. The match loosens in steps when too few are alike:
    /// first activity is only "exercise or not", then insulin on board is dropped. Exercise
    /// versus not always has to match: exercise changes what happens next too much to mix.
    struct Match: Equatable {
        var insulin: Bool
        /// True: still, moving and exercise each match only themselves.
        var exactActivity: Bool
    }

    /// The direction the middle path takes, if it moves enough to matter.
    enum Tendency: Equatable {
        case rises(to: Double, after: TimeInterval)
        case falls(to: Double, after: TimeInterval)
        case steady
    }

    /// From now, every `step`, in display units. Each past path is shifted to start at now's value.
    var bins: [HomeHistoryBin]
    /// How many separate past moments matched.
    var episodes: Int
    var tendency: Tendency
    var match: Match

    static let step: TimeInterval = 10 * 60
    static let horizon: TimeInterval = 3 * 3600
    static let minEpisodes = 6
    /// Similar level: within 8 mg/dL or 8%, whichever is wider. Similar direction: within
    /// 0.5 mg/dL per minute (a trend arrow step is 1). Widened up to twice if too few match.
    static let levelTolerance = (mgdl: 8.0, fraction: 0.08)
    static let rateTolerance = 0.5
    /// Similar insulin on board: within 0.75 U or 25%, whichever is wider (widened with the rest).
    static let iobTolerance = (units: 0.75, fraction: 0.25)
    static let widening = [1.0, 1.5, 2.0]
    /// Past moments closer together than this are one episode, so a long stretch at the same
    /// level doesn't count many times.
    static let episodeGap: TimeInterval = 45 * 60
    /// The middle path has to move at least this much (mg/dL) to be called a rise or fall.
    static let meaningfulChange = 15.0

    /// The band step covering `date`, if there is one.
    func bin(near date: Date) -> HomeHistoryBin? {
        guard let nearest = bins.min(by: { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }),
              abs(nearest.date.timeIntervalSince(date)) <= HomeOutcome.step / 2 + 1 else { return nil }
        return nearest
    }

    /// Now's level and rate from today's readings (mg/dL, sorted by date): the latest reading,
    /// against the one nearest 15 minutes before it.
    static func situation(from recent: [AOGlucosePoint]) -> Situation? {
        guard let last = recent.last, let rate = rate(at: recent.count - 1, in: recent) else { return nil }
        return Situation(date: last.date, mgdl: last.mgdl, rate: rate)
    }

    /// mg/dL per minute at `points[index]`, from the reading 10–20 minutes before it (nearest 15).
    static func rate(at index: Int, in points: [AOGlucosePoint]) -> Double? {
        let p = points[index]
        let target = p.date.addingTimeInterval(-15 * 60)
        var best: AOGlucosePoint?
        var j = index - 1
        while j >= 0 {
            let q = points[j]
            let ago = p.date.timeIntervalSince(q.date)
            if ago > 20 * 60 { break }
            if ago >= 10 * 60, best == nil || abs(q.date.timeIntervalSince(target)) < abs(best!.date.timeIntervalSince(target)) {
                best = q
            }
            j -= 1
        }
        guard let before = best else { return nil }
        return (p.mgdl - before.mgdl) / (p.date.timeIntervalSince(before.date) / 60)
    }

    /// Glucose at `date`, interpolated between readings up to 15 minutes apart.
    static func value(at date: Date, in points: [AOGlucosePoint]) -> Double? {
        var lo = 0, hi = points.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if points[mid].date < date { lo = mid + 1 } else { hi = mid }
        }
        if lo < points.count, points[lo].date == date { return points[lo].mgdl }
        guard lo > 0, lo < points.count else { return nil }
        let a = points[lo - 1], b = points[lo]
        let gap = b.date.timeIntervalSince(a.date)
        guard gap > 0, gap <= 15 * 60 else { return nil }
        return a.mgdl + (b.mgdl - a.mgdl) * date.timeIntervalSince(a.date) / gap
    }

    /// - Parameters:
    ///   - points: Past readings in mg/dL, sorted by date, all at least `horizon` before now
    ///     (so every match has had time to play out).
    ///   - convert: mg/dL to the display unit (must be linear: it's applied to values, not differences).
    ///   - features: Insulin on board and activity at a past moment. Without it (or without
    ///     `situation.iob`), moments are matched on glucose alone, or glucose and activity.
    static func build(points: [AOGlucosePoint], situation now: Situation, convert: (Double) -> Double,
                      features: ((Date) -> (iob: Double?, activity: Activity))? = nil) -> HomeOutcome? {
        guard points.count > 3 else { return nil }
        let rates: [Double?] = points.indices.map { rate(at: $0, in: points) }
        var featureCache: [Int: (iob: Double?, activity: Activity)] = [:]
        func featuresAt(_ i: Int) -> (iob: Double?, activity: Activity) {
            if let f = featureCache[i] { return f }
            let f: (iob: Double?, activity: Activity) = features?(points[i].date) ?? (iob: nil, activity: .still)
            featureCache[i] = f
            return f
        }

        let canUseInsulin = now.iob != nil && features != nil
        let tiers: [Match] = (canUseInsulin ? [Match(insulin: true, exactActivity: true), Match(insulin: true, exactActivity: false)] : [])
            + [Match(insulin: false, exactActivity: true), Match(insulin: false, exactActivity: false)]

        var episodes: [(index: Int, score: Double)] = []
        var used = tiers[0]
        tierLoop: for tier in tiers {
            for factor in widening {
                let levelTol = max(levelTolerance.mgdl, levelTolerance.fraction * now.mgdl) * factor
                let rateTol = rateTolerance * factor
                let iobTol = max(iobTolerance.units, iobTolerance.fraction * (now.iob ?? 0)) * factor
                episodes = []
                var group: (index: Int, score: Double, last: Date)?
                for (i, p) in points.enumerated() {
                    guard let r = rates[i] else { continue }
                    let dLevel = abs(p.mgdl - now.mgdl), dRate = abs(r - now.rate)
                    guard dLevel <= levelTol, dRate <= rateTol else { continue }
                    let f = featuresAt(i)
                    let activityMatches = tier.exactActivity
                        ? f.activity == now.activity
                        : (f.activity == .exercise) == (now.activity == .exercise)
                    guard activityMatches else { continue }
                    var score = dLevel / levelTol + dRate / rateTol
                    if tier.insulin {
                        guard let iob = f.iob, let nowIOB = now.iob, abs(iob - nowIOB) <= iobTol else { continue }
                        score += abs(iob - nowIOB) / iobTol
                    }
                    if let g = group, p.date.timeIntervalSince(g.last) <= episodeGap {
                        group = score < g.score ? (i, score, p.date) : (g.index, g.score, p.date)
                    } else {
                        if let g = group { episodes.append((g.index, g.score)) }
                        group = (i, score, p.date)
                    }
                }
                if let g = group { episodes.append((g.index, g.score)) }
                if episodes.count >= minEpisodes {
                    used = tier
                    break tierLoop
                }
            }
        }
        guard episodes.count >= minEpisodes else { return nil }

        // Each episode's path, as changes from where it started, laid onto now's value.
        let stepCount = Int(horizon / step)
        let needed = max(minEpisodes - 2, Int((Double(episodes.count) * 0.6).rounded(.up)))
        var medians: [Double] = []
        var bins: [HomeHistoryBin] = []
        for k in 0...stepCount {
            let offset = Double(k) * step
            let values: [Double] = episodes.compactMap { e in
                let start = points[e.index]
                guard let v = value(at: start.date.addingTimeInterval(offset), in: points) else { return nil }
                return now.mgdl + (v - start.mgdl)
            }
            guard values.count >= needed else { break }   // stop where too few paths have data
            let sorted = values.sorted()
            let median = percentile(sorted, 0.5)
            medians.append(median)
            bins.append(HomeHistoryBin(date: now.date.addingTimeInterval(offset),
                                       low: convert(percentile(sorted, 0.1)),
                                       lowerQuartile: convert(percentile(sorted, 0.25)),
                                       median: convert(median),
                                       upperQuartile: convert(percentile(sorted, 0.75)),
                                       high: convert(percentile(sorted, 0.9))))
        }
        guard bins.count >= 4 else { return nil }

        var tendency = Tendency.steady
        if let hi = medians.indices.max(by: { medians[$0] < medians[$1] }),
           let lo = medians.indices.min(by: { medians[$0] < medians[$1] }) {
            let rise = medians[hi] - now.mgdl, fall = now.mgdl - medians[lo]
            if max(rise, fall) >= meaningfulChange {
                tendency = rise >= fall
                    ? .rises(to: convert(medians[hi]), after: Double(hi) * step)
                    : .falls(to: convert(medians[lo]), after: Double(lo) * step)
            }
        }
        return HomeOutcome(bins: bins, episodes: episodes.count, tendency: tendency, match: used)
    }

    /// `sorted` must be sorted ascending and non-empty.
    static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        let pos = p * Double(sorted.count - 1)
        let lower = Int(pos.rounded(.down)), upper = Int(pos.rounded(.up))
        return sorted[lower] + (sorted[upper] - sorted[lower]) * (pos - Double(lower))
    }
}

/// Insulin and activity around past moments, for matching them with now.
struct HomeOutcomeContext {
    /// Sorted by start.
    var doses: [AOInsulinDose]
    /// Sorted by start: Health workouts plus rides and runs detected from motion.
    var workouts: [AOWorkout]
    /// Hourly step totals (stamped mid-hour), sorted by date.
    var steps: [AOMetricSample]

    static let empty = HomeOutcomeContext(doses: [], workouts: [], steps: [])
    private static let rules = AOSignalRules()

    init(doses: [AOInsulinDose], workouts: [AOWorkout], steps: [AOMetricSample]) {
        self.doses = doses.sorted { $0.start < $1.start }
        self.workouts = workouts.sorted { $0.start < $1.start }
        self.steps = steps.sorted { $0.date < $1.date }
    }

    /// The older part (cached once a day) before `boundary`, the recent part from it on.
    static func merged(older: HomeOutcomeContext, recent: HomeOutcomeContext, boundary: Date) -> HomeOutcomeContext {
        HomeOutcomeContext(doses: older.doses.filter { $0.start < boundary } + recent.doses.filter { $0.start >= boundary },
                           workouts: older.workouts.filter { $0.start < boundary } + recent.workouts.filter { $0.start >= boundary },
                           steps: older.steps.filter { $0.date < boundary } + recent.steps.filter { $0.date >= boundary })
    }

    /// Insulin on board at `date`, the same way the adaptive layer counts it.
    func iob(at date: Date) -> Double {
        let lookback = date.addingTimeInterval(-12 * 3600)
        var lo = 0, hi = doses.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if doses[mid].start < lookback { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        var window: [AOInsulinDose] = []
        while i < doses.count, doses[i].start <= date {
            window.append(doses[i])
            i += 1
        }
        return AOInsulinModel.onBoard(window, at: date)
    }

    func activity(at date: Date) -> HomeOutcome.Activity {
        let rules = Self.rules
        var result = HomeOutcome.Activity.still
        for w in workouts where w.start <= date && w.duration >= rules.minWorkoutDuration {
            let sinceEnd = date.timeIntervalSince(w.end)
            if sinceEnd < rules.exerciseEarlyWindow { return .exercise }   // during, or within 3 h after
            if sinceEnd < rules.exerciseLateWindow { result = .moving }
        }
        if result == .still, AOSignalRules.steps(in: stepsNear(date), before: date) >= rules.recentMovementSteps {
            result = .moving
        }
        return result
    }

    /// The step samples from the 2 hours before `date` (binary search, so this stays fast over 90 days).
    private func stepsNear(_ date: Date) -> [AOMetricSample] {
        let start = date.addingTimeInterval(-2 * 3600)
        var lo = 0, hi = steps.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if steps[mid].date < start { lo = mid + 1 } else { hi = mid }
        }
        var out: [AOMetricSample] = []
        var i = lo
        while i < steps.count, steps[i].date < date { out.append(steps[i]); i += 1 }
        return out
    }
}

/// Reads past glucose from Apple Health (Loop only keeps 7 days on the phone), caches it once
/// per day, and finds what usually happened next from moments like now.
final class HomeGlucoseHistoryLoader {
    private let reader: AOHealthHistoryReader
    private var cache: (dayStart: Date, points: [AOGlucosePoint], context: HomeOutcomeContext?)?
    private var fetching = false
    /// Insulin, workouts and steps between two dates (from the adaptive layer); nil if unavailable.
    var contextProvider: ((Date, Date) async -> HomeOutcomeContext?)?
    /// The older context is cached up to here; the recent part is read on every refresh.
    private static func boundary(dayStart: Date) -> Date { dayStart.addingTimeInterval(-12 * 3600) }
    private var pending: (() -> Void)?
    /// More days means more similar moments to learn from, especially for lows and highs.
    static let days = 90
    private let queue = DispatchQueue(label: "com.loopkit.Loop.HomeHistory", qos: .userInitiated)

    init(healthStore: HKHealthStore) {
        reader = AOHealthHistoryReader(healthStore: healthStore)
    }

    /// - Parameter recent: Today's readings in mg/dL, sorted; the last one is now.
    /// Calls back on the main queue. Cheap after the first read of the day; safe to call on every refresh.
    func outcome(recent: [AOGlucosePoint], unit: HKUnit, completion: @escaping (HomeOutcome?) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let dayStart = Calendar.current.startOfDay(for: Date())
        guard let cache = cache, cache.dayStart == dayStart else {
            pending = { [weak self] in self?.outcome(recent: recent, unit: unit, completion: completion) }
            fetch(dayStart: dayStart)
            return
        }
        guard let baseSituation = HomeOutcome.situation(from: recent) else {
            completion(nil)
            return
        }
        // Today's earlier readings count too, once they're old enough to have played out.
        let cutoff = baseSituation.date.addingTimeInterval(-HomeOutcome.horizon)
        let points = cache.points + recent.filter { $0.date > dayStart && $0.date <= cutoff }
        let older = cache.context
        let provider = contextProvider
        let boundary = Self.boundary(dayStart: dayStart)
        let queue = self.queue
        Task {
            var merged: HomeOutcomeContext?
            if let older = older, let recentContext = await provider?(boundary, Date()) {
                merged = HomeOutcomeContext.merged(older: older, recent: recentContext, boundary: boundary)
            }
            let context = merged
            queue.async {
                var situation = baseSituation
                var features: ((Date) -> (iob: Double?, activity: HomeOutcome.Activity))?
                if let context = context {
                    situation.iob = context.iob(at: situation.date)
                    situation.activity = context.activity(at: situation.date)
                    features = { date in (iob: Optional(context.iob(at: date)), activity: context.activity(at: date)) }
                }
                let outcome = HomeOutcome.build(points: points, situation: situation, convert: { mgdl in
                    unit == .milligramsPerDeciliter ? mgdl : HKQuantity(unit: .milligramsPerDeciliter, doubleValue: mgdl).doubleValue(for: unit)
                }, features: features)
                DispatchQueue.main.async { completion(outcome) }
            }
        }
    }

    private func fetch(dayStart: Date) {
        guard !fetching else { return }
        fetching = true
        let start = Calendar.current.date(byAdding: .day, value: -(Self.days + 1), to: dayStart) ?? dayStart
        let reader = self.reader
        let provider = contextProvider
        let boundary = Self.boundary(dayStart: dayStart)
        Task {
            // Up to the start of today: today's readings come from Loop's own store.
            let points = try? await reader.glucose(start: start, end: dayStart)
            let context = await provider?(start, boundary)
            DispatchQueue.main.async {
                self.fetching = false
                // A failed read (Health is unreadable while the phone is locked) is retried on the next refresh.
                guard let points = points else { return }
                self.cache = (dayStart, points.sorted { $0.date < $1.date }, context)
                let next = self.pending
                self.pending = nil
                next?()
            }
        }
    }
}

/// Each of the last 14 days' insulin from midnight up to the current clock time, from Apple
/// Health (read once a day), so today's total can be compared with a typical day by now.
final class HomeInsulinHistoryLoader {
    private let reader: AOHealthHistoryReader
    private var cache: (dayStart: Date, doses: [AOInsulinDose])?
    private var fetching = false
    private var pending: (() -> Void)?
    private static let days = 14

    init(healthStore: HKHealthStore) {
        reader = AOHealthHistoryReader(healthStore: healthStore)
    }

    /// Calls back on the main queue with one total per past day (days with nothing recorded are 0).
    func sameTimeTotals(completion: @escaping ([Double]) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        let calendar = Calendar.current
        let now = Date()
        let dayStart = calendar.startOfDay(for: now)
        guard let cache = cache, cache.dayStart == dayStart else {
            pending = { [weak self] in self?.sameTimeTotals(completion: completion) }
            fetch(dayStart: dayStart)
            return
        }
        completion(Self.sameTimeTotals(doses: cache.doses, now: now, days: Self.days, calendar: calendar))
    }

    /// Each of the `days` days before `now`'s day: insulin from midnight up to the same clock time
    /// as `now`. Doses are spread evenly over their duration, so basal running across the cutoff
    /// (or across midnight) counts only the part inside the day's window. Days with nothing are 0.
    static func sameTimeTotals(doses: [AOInsulinDose], now: Date, days: Int, calendar: Calendar = .current) -> [Double] {
        let dayStart = calendar.startOfDay(for: now)
        let clock = calendar.dateComponents([.hour, .minute, .second], from: now)
        let elapsed = now.timeIntervalSince(dayStart)
        return (1...max(days, 1)).compactMap { k -> Double? in
            guard let start = calendar.date(byAdding: .day, value: -k, to: dayStart) else { return nil }
            // Same clock time, not the same seconds since midnight: they differ on clock-change days.
            let end = calendar.date(bySettingHour: clock.hour ?? 0, minute: clock.minute ?? 0, second: clock.second ?? 0, of: start)
                ?? start.addingTimeInterval(elapsed)
            return doses.reduce(0.0) { (sum: Double, dose: AOInsulinDose) -> Double in
                let duration = dose.end.timeIntervalSince(dose.start)
                if duration <= 0 {
                    return dose.start >= start && dose.start < end ? sum + dose.units : sum
                }
                let overlap = min(dose.end, end).timeIntervalSince(max(dose.start, start))
                return overlap > 0 ? sum + dose.units * overlap / duration : sum
            }
        }
    }

    private func fetch(dayStart: Date) {
        guard !fetching else { return }
        fetching = true
        let start = Calendar.current.date(byAdding: .day, value: -Self.days, to: dayStart) ?? dayStart
        let reader = self.reader
        Task {
            let doses = try? await reader.insulin(start: start, end: dayStart)
            DispatchQueue.main.async {
                self.fetching = false
                guard let doses = doses else { return }
                self.cache = (dayStart, doses)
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

    private var isStale: Bool {
        guard let date = model.glucoseDate else { return true }
        return Date().timeIntervalSince(date) > 15 * 60
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // Trend arrow over the unit, both beside the number; the unit sits on its baseline.
            HStack(alignment: .lastTextBaseline, spacing: 6) {
                Text(model.currentGlucose.map(model.format) ?? "--")
                    .homeStyle(.display)
                    .foregroundColor(isStale ? HomeTheme.muted : HomeTheme.ink)
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                VStack(alignment: .leading, spacing: 0) {
                    if let trend = model.trendSymbol, !isStale {
                        Text(trend)
                            .homeStyle(.trend)
                            .foregroundColor(HomeTheme.today)
                    }
                    Text(model.unitLabel)
                        .homeStyle(.label)
                        .foregroundColor(HomeTheme.muted)
                }
            }
            .layoutPriority(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityValue)

            Spacer(minLength: 12)

            HomeBolusPanel(model: model)
                .frame(width: HomeLayout.pickerWidth)
                .frame(maxHeight: .infinity)
        }
        .fixedSize(horizontal: false, vertical: true)
        // No card behind the number: it sits on the screen background; only the bolus panel is filled.
        .padding(.horizontal, HomeLayout.edge)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessibilityValue: String {
        guard let value = model.currentGlucose else { return NSLocalizedString("No glucose reading", comment: "") }
        var text = "\(model.format(value)) \(model.unitLabel)"
        if let trend = model.trendDescription, !isStale { text += ", " + trend }
        if let date = model.glucoseDate { text += ", " + ageText(date) }
        return text
    }

    private func ageText(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date) / 60)
        if minutes < 1 { return NSLocalizedString("Just now", comment: "Glucose age") }
        return String(format: NSLocalizedString("%d min ago", comment: "Glucose age (1: minutes)"), minutes)
    }
}

// MARK: - Bolus panel

/// Beside the glucose number: the bolus being delivered (tap to cancel), or the last one.
struct HomeBolusPanel: View {
    @ObservedObject var model: HomeViewModel

    private var isActive: Bool { model.bolus != .idle }
    private var isSuspended: Bool {
        if case .suspended = model.bolus { return true }
        return false
    }

    var body: some View {
        Button {
            switch model.bolus {
            case .delivering: model.onCancelBolus()
            case .idle: model.onInsulinTap()
            case .suspended(let resuming): if !resuming { model.onResumeInsulin() }
            case .starting, .canceling: break
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                content
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(isSuspended ? HomeTheme.coral.opacity(0.12) : isActive ? HomeTheme.blueSoft : HomeTheme.chipNeutral)
            )
            .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.25), value: model.bolus)
        .accessibilityElement(children: .combine)
        .accessibilityHint(accessibilityHint)
    }

    @ViewBuilder
    private var content: some View {
        switch model.bolus {
        case .idle:
            Text(NSLocalizedString("Last bolus", comment: "Home bolus panel title"))
                .homeStyle(.label)
                .foregroundColor(HomeTheme.muted)
            if let last = model.lastBolus {
                unitsLine(model.formatUnits(last.units), color: HomeTheme.ink)
                    .padding(.top, 6)
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    Text(relative(last.date))
                        .homeStyle(.caption)
                        .foregroundColor(HomeTheme.muted)
                        .lineLimit(1)
                }
                .padding(.top, 2)
            } else {
                Text(NSLocalizedString("None in 24 h", comment: "Home bolus panel: no bolus in the last day"))
                    .homeStyle(.body)
                    .foregroundColor(HomeTheme.muted)
                    .padding(.top, 6)
            }
        case .starting:
            status(NSLocalizedString("Starting bolus", comment: "Home bolus panel: bolus being sent"))
        case .canceling:
            status(NSLocalizedString("Canceling", comment: "Home bolus panel: bolus being canceled"))
        case .suspended(let resuming):
            Text(NSLocalizedString("Insulin suspended", comment: "Home bolus panel: pump delivery suspended"))
                .homeStyle(.label)
                .foregroundColor(HomeTheme.redText)
            if resuming {
                ProgressView()
                    .tint(HomeTheme.redText)
                    .padding(.top, 8)
            } else {
                Text(NSLocalizedString("Tap to resume", comment: "Home bolus panel: resume suspended delivery"))
                    .homeStyle(.body)
                    .foregroundColor(HomeTheme.ink)
                    .padding(.top, 6)
            }
        case .delivering(let delivered, let total):
            // Same height as the idle panel, so the chart below doesn't jump when a bolus starts:
            // the cancel mark sits beside the title instead of a "Tap to cancel" line.
            HStack(alignment: .center, spacing: 4) {
                Text(NSLocalizedString("Bolusing", comment: "Home bolus panel title while delivering"))
                    .homeStyle(.label)
                    .foregroundColor(HomeTheme.today)
                Spacer(minLength: 0)
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundColor(HomeTheme.today)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(model.formatUnits(delivered))
                    .homeStyle(.value)
                    .foregroundColor(HomeTheme.ink)
                    .contentTransition(.numericText())
                Text(String(format: NSLocalizedString("of %@ U", comment: "Home bolus panel: total units (1: units)"), model.formatUnits(total)))
                    .homeStyle(.caption)
                    .foregroundColor(HomeTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.top, 6)
            HomeBolusProgressBar(fraction: total > 0 ? delivered / total : 0)
                .padding(.top, 10)
        }
    }

    private func unitsLine(_ units: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(units).homeStyle(.value).foregroundColor(color)
            Text("U").homeStyle(.label).foregroundColor(HomeTheme.muted)
        }
    }

    private func status(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .homeStyle(.label)
                .foregroundColor(HomeTheme.today)
            ProgressView()
                .tint(HomeTheme.today)
        }
    }

    private func relative(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date) / 60)
        if minutes < 1 { return NSLocalizedString("Just now", comment: "Last bolus age") }
        if minutes < 60 { return String(format: NSLocalizedString("%d min ago", comment: "Last bolus age (1: minutes)"), minutes) }
        let hours = minutes / 60, rest = minutes % 60
        if hours < 6 && rest > 0 {
            return String(format: NSLocalizedString("%1$d h %2$d min ago", comment: "Last bolus age (1: hours, 2: minutes)"), hours, rest)
        }
        return date.formatted(date: .omitted, time: .shortened)
    }

    private var accessibilityHint: String {
        switch model.bolus {
        case .delivering: return NSLocalizedString("Cancels the bolus after you confirm", comment: "")
        case .idle: return NSLocalizedString("Shows insulin history", comment: "")
        case .suspended(resuming: false): return NSLocalizedString("Resumes insulin delivery", comment: "")
        default: return ""
        }
    }
}

/// A soft rounded bar for bolus progress. Drawn in SwiftUI (not ProgressView) so it matches the
/// panel's rounded shapes, eases between pump updates and shows up in the CI screenshots.
struct HomeBolusProgressBar: View {
    let fraction: Double

    var body: some View {
        let f = min(max(fraction, 0), 1)
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(HomeTheme.today.opacity(0.18))
                Capsule().fill(HomeTheme.today)
                    .frame(width: max(geo.size.height, geo.size.width * f))
            }
        }
        .frame(height: 6)
        .animation(.easeOut(duration: 0.4), value: f)
        .accessibilityHidden(true)
    }
}

// MARK: - Chart

struct HomeGlucoseChartView: View {
    @ObservedObject var model: HomeViewModel

    /// The "usually next" bands stay quiet so today's line reads first. The inner band sits on
    /// the outer one, so the middle half shows at roughly double this.
    static let outerBandOpacity = 0.07
    static let innerBandOpacity = 0.07

    /// Where the finger is while scrubbing; nil otherwise.
    @State private var scrubDate: Date?
    @State private var scrubbing = false
    @State private var zooming = false
    /// The y range is held still while pinching or dragging, so only time moves; it settles
    /// to fit what's on screen when your fingers lift.
    @State private var heldYDomain: ClosedRange<Double>?
    @Environment(\.homeStaticRender) private var staticRender

    private var yDomain: ClosedRange<Double> { heldYDomain ?? model.yDomain }

    /// What the chart says at one moment: your reading (or Loop's prediction, ahead of now)
    /// and, ahead of now, what usually happens from moments like this.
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
        return Readout(date: snapped, value: hit?.value, isPrediction: date > now && hit != nil, usual: model.outcome?.bin(near: snapped))
    }

    var body: some View {
        let window = model.chartWindow
        let now = Date()
        // The big dot marks your current reading, the same one shown in the big number. Only the
        // newest reading gets it, and only when it's on screen: scrolled back into the past, the
        // last point in view isn't "now" and marking it like that reads as a wrong current value.
        let latest = model.glucose.max { $0.date < $1.date }.flatMap { window.contains($0.date) ? $0 : nil }
        let scrub = scrubDate.map { readout(at: $0, now: now) }
        let drawWindow = model.drawWindow
        let bins = (model.outcome?.bins ?? []).filter { drawWindow.contains($0.date) }
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                legend(color: HomeTheme.today, height: 3, text: NSLocalizedString("Today", comment: "Home chart legend: today's line"))
                if model.outcome != nil {
                    usuallyLegend
                }
                Spacer(minLength: 4)
                if let text = tendencyText {
                    Text(text)
                        .homeStyle(.label)
                        .foregroundColor(HomeTheme.historyMedian)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, HomeLayout.edge)

            Chart {
                if let range = model.targetRange {
                    RectangleMark(xStart: .value("Start", window.lowerBound),
                                  xEnd: .value("End", window.upperBound),
                                  yStart: .value("Low", range.lowerBound),
                                  yEnd: .value("High", range.upperBound))
                        .foregroundStyle(HomeTheme.greenSoft)
                }

                // Usually next, from now: middle 80% (light), middle half (a bit stronger), median line.
                ForEach(bins, id: \.date) { bin in
                    AreaMark(x: .value("Time", bin.date),
                             yStart: .value("Low", bin.low),
                             yEnd: .value("High", bin.high),
                             series: .value("Band", "Outer"))
                        .foregroundStyle(HomeTheme.history.opacity(Self.outerBandOpacity))
                        .interpolationMethod(.catmullRom)
                }
                ForEach(bins, id: \.date) { bin in
                    AreaMark(x: .value("Time", bin.date),
                             yStart: .value("Lower quartile", bin.lowerQuartile),
                             yEnd: .value("Upper quartile", bin.upperQuartile),
                             series: .value("Band", "Inner"))
                        .foregroundStyle(HomeTheme.history.opacity(Self.innerBandOpacity))
                        .interpolationMethod(.catmullRom)
                }
                ForEach(bins, id: \.date) { bin in
                    LineMark(x: .value("Time", bin.date), y: .value("Glucose", bin.median), series: .value("Line", "Usually"))
                        .foregroundStyle(HomeTheme.historyMedian)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.catmullRom)
                }

                ForEach(yTicks, id: \.self) { value in
                    RuleMark(y: .value("Grid", value))
                        .foregroundStyle(HomeTheme.muted.opacity(0.14))
                        .lineStyle(StrokeStyle(lineWidth: 0.5))
                }

                RuleMark(x: .value("Now", now))
                    .foregroundStyle(HomeTheme.muted.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))

                ForEach(model.predicted.filter { drawWindow.contains($0.date) }) { p in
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

                // Your target, named on the green band at the right edge so the band reads as a
                // reference rather than decoration. Drawn over the lines, on a chip of the band's
                // own green, like the y labels.
                if let range = model.targetRange {
                    RuleMark(y: .value("Target", range.upperBound))
                        .foregroundStyle(Color.clear)
                        .lineStyle(StrokeStyle(lineWidth: 0))
                        .annotation(position: .bottom, alignment: .trailing, spacing: 2) {
                            Text(Self.targetText(range, format: model.format))
                                .homeStyle(.caption)
                                .foregroundColor(HomeTheme.greenInk)
                                .monospacedDigit()
                                .padding(.horizontal, Self.labelChipPadding)
                                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(HomeTheme.greenSoft))
                                .padding(.trailing, HomeLayout.edge - Self.labelChipPadding)
                                .accessibilityHidden(true)
                        }
                }

                // Value labels sit inside the plot, on their gridlines, so the chart can run edge to
                // edge. Added last so they draw over today's line, on a small chip filled with
                // whatever is behind it (the screen, or the green target band). A line passing
                // behind is cut cleanly at the chip's edge, like a label on a map, instead of
                // fading into a blurred halo.
                ForEach(yTicks, id: \.self) { value in
                    RuleMark(y: .value("Label", value))
                        .foregroundStyle(Color.clear)
                        .lineStyle(StrokeStyle(lineWidth: 0))
                        .annotation(position: .top, alignment: .leading, spacing: 1) {
                            Text(model.formatTick(value))
                                .homeStyle(.caption)
                                .foregroundColor(HomeTheme.muted)
                                .padding(.horizontal, Self.labelChipPadding)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Self.labelChipFill(for: value, targetRange: model.targetRange, yDomain: yDomain))
                                )
                                .padding(.leading, 22 - Self.labelChipPadding)
                                .accessibilityHidden(true)
                        }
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
                            .foregroundStyle(HomeTheme.ground)
                            .symbolSize(200)
                        PointMark(x: .value("Time", scrub.date), y: .value("Glucose", value))
                            .foregroundStyle(scrub.isPrediction ? HomeTheme.prediction : HomeTheme.today)
                            .symbolSize(90)
                    }
                }
            }
            .chartXScale(domain: window)
            .chartYScale(domain: yDomain)
            .chartPlotStyle { $0.clipped() }
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: xTicks(window)) { _ in
                    AxisValueLabel(format: .dateTime.hour(), verticalSpacing: 3)
                        .font(HomeType.font(.caption))
                        .foregroundStyle(HomeTheme.muted)
                }
            }
            .chartYAxis(.hidden)
            .chartOverlay { proxy in
                GeometryReader { geo in
                    let plot = proxy.plotFrame.map { geo[$0] } ?? geo.frame(in: .local)
                    ZStack(alignment: .topLeading) {
                        if !staticRender {
                        HomeChartGestureView(
                            // A tap only stops a glide; it doesn't open anything.
                            onTap: {},
                            onScrub: { phase, x in handleScrub(phase, x: x, proxy: proxy, plot: plot) },
                            onPinch: { phase, scale, x in handlePinch(phase, scale: scale, x: x, plot: plot) },
                            onPan: { phase, dx in handlePan(phase, dx: dx, plot: plot) }
                        )
                        }
                        if zooming {
                            Text(spanText)
                                .homeStyle(.label)
                                .foregroundColor(HomeTheme.ink)
                                .monospacedDigit()
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(HomeTheme.card).shadow(color: Color.black.opacity(0.12), radius: 8, y: 3))
                                .frame(width: plot.width)
                                .offset(x: plot.minX, y: plot.minY + 6)
                                .allowsHitTesting(false)
                                .transition(.opacity)
                        }
                        if model.isNowHidden && scrub == nil {
                            nowButton
                                .padding(.horizontal, 12)
                                .frame(width: plot.width, alignment: model.start > 0 ? .leading : .trailing)
                                .offset(x: plot.minX, y: plot.minY + 6)
                                .transition(.opacity)
                        }
                        if let scrub = scrub, let x = proxy.position(forX: scrub.date) {
                            let width: CGFloat = 156
                            readoutBubble(scrub)
                                .frame(width: width, alignment: .leading)
                                .offset(x: min(max(plot.minX + x - width / 2, plot.minX + 8), plot.maxX - width - 8),
                                        y: plot.minY + 2)
                                .allowsHitTesting(false)
                        }
                    }
                }
            }
            // Left scrolled away (or zoomed off-center) and untouched, the chart eases back to now.
            .onReceive(Timer.publish(every: 15, on: .main, in: .common).autoconnect()) { now in
                guard !staticRender, !scrubbing, !zooming, model.isAwayFromNow else { return }
                withAnimation(.easeInOut(duration: 0.35)) { model.returnToNowIfIdle(now: now) }
            }
            .sensoryFeedback(.selection, trigger: scrub?.date)
            .sensoryFeedback(.impact(weight: .light), trigger: scrubbing) { _, started in started }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NSLocalizedString("Glucose chart: today, Loop's prediction, and what usually happens next from here.", comment: "Home chart accessibility label"))
            .accessibilityValue(model.targetRange.map { Self.targetText($0, format: model.format) } ?? "")

        }
        // No card: the chart sits on the screen background and runs to both edges of the phone.
        .padding(.top, 8)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Press and hold, then drag, to read values. A tap does nothing (it only stops a glide).
    private func handleScrub(_ phase: HomeChartGestureView.Phase, x: CGFloat, proxy: ChartProxy, plot: CGRect) {
        switch phase {
        case .began, .changed:
            if !scrubbing {
                scrubbing = true
                model.onScrubbingChange(true)
            }
            let window = model.chartWindow
            let px = min(max(x - plot.minX, 0), plot.width)
            if let date: Date = proxy.value(atX: px) {
                scrubDate = min(max(date, window.lowerBound), window.upperBound)
            }
        case .ended:
            endScrub()
        }
    }

    /// Two fingers zoom time only, around the point between them, and move it as they slide.
    private func handlePinch(_ phase: HomeChartGestureView.Phase, scale: CGFloat, x: CGFloat, plot: CGRect) {
        guard plot.width > 0 else { return }
        switch phase {
        case .began:
            endScrub()
            beginInteraction()
            withAnimation(.easeOut(duration: 0.15)) { zooming = true }
            model.onScrubbingChange(true)
        case .changed:
            let fraction = min(max((x - plot.minX) / plot.width, 0), 1)
            model.zoom(by: Double(scale), aroundFraction: Double(fraction))
            model.noteMoved()
        case .ended:
            withAnimation(.easeOut(duration: 0.25)) { zooming = false }
            model.onScrubbingChange(false)
            model.saveZoom()
            endInteraction()
        }
    }

    /// A sideways drag moves through time; the chart keeps gliding briefly after a flick.
    private func handlePan(_ phase: HomeChartGestureView.Phase, dx: CGFloat, plot: CGRect) {
        guard plot.width > 0 else { return }
        switch phase {
        case .began:
            endScrub()
            beginInteraction()
        case .changed:
            model.pan(byFraction: Double(dx / plot.width))
            model.noteMoved()
        case .ended:
            endInteraction()
        }
    }

    private func beginInteraction() {
        if heldYDomain == nil { heldYDomain = model.yDomain }
    }

    private func endInteraction() {
        guard !zooming else { return }
        withAnimation(.easeInOut(duration: 0.3)) { heldYDomain = nil }
    }

    private func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        scrubDate = nil
        model.onScrubbingChange(false)
    }

    /// How much time is on screen: "45 min", "1.5 h", "6 h", "30 h".
    private var spanText: String {
        let hours = model.span / 3600
        if hours < 1.25 {
            return String(format: NSLocalizedString("%d min", comment: "Home chart time span (1: minutes)"), Int((hours * 60 / 5).rounded() * 5))
        }
        let rounded = hours < 6 ? (hours * 2).rounded() / 2 : hours.rounded()
        let text = rounded.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(rounded)) : String(format: "%.1f", rounded)
        return String(format: NSLocalizedString("%@ h", comment: "Home chart time span (1: hours)"), text)
    }

    /// Shown when you've scrolled away from now; brings it back.
    private var nowButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.35)) { model.showNow() }
        } label: {
            HStack(spacing: 4) {
                if model.start > 0 { Image(systemName: "chevron.left") }
                Text(NSLocalizedString("Now", comment: "Home chart button: scroll back to the current time"))
                    .homeStyle(.label)
                if model.start <= 0 { Image(systemName: "chevron.right") }
            }
            .font(HomeType.font(.label))
            .foregroundColor(HomeTheme.ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(HomeTheme.card).shadow(color: Color.black.opacity(0.12), radius: 8, y: 3))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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
                Text(String(format: NSLocalizedString("Usually %@ · %@–%@", comment: "Chart scrub readout: what usually happens next from moments like now, median and middle-80% range (1: median, 2: low, 3: high)"),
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

    /// Whole hours at a stride that keeps about three or four labels at any zoom, skipping any
    /// near either edge so no label is cut off where the chart meets the screen edge.
    private func xTicks(_ window: ClosedRange<Date>) -> [Date] {
        let calendar = Calendar.current
        let spanHours = window.upperBound.timeIntervalSince(window.lowerBound) / 3600
        let stride = [1, 2, 3, 4, 6, 8, 12].first { spanHours / Double($0) <= 4 } ?? 12
        let margin: TimeInterval = min(25 * 60, spanHours * 3600 * 0.07)
        // Hour labels start at their tick and run right, so the right edge needs room for a
        // whole label ("12 PM" is about a tenth of the width); otherwise it gets cut off.
        let trailingMargin = max(margin, spanHours * 3600 * 0.1)
        guard var hour = calendar.dateInterval(of: .hour, for: window.lowerBound)?.end else { return [] }
        var ticks: [Date] = []
        while hour < window.upperBound {
            if calendar.component(.hour, from: hour) % stride == 0,
               hour.timeIntervalSince(window.lowerBound) >= margin,
               window.upperBound.timeIntervalSince(hour) >= trailingMargin {
                ticks.append(hour)
            }
            hour = hour.addingTimeInterval(3600)
        }
        return ticks
    }

    /// "Target 100–120", or "Target 110" when the range is a single value (as it shows).
    static func targetText(_ range: ClosedRange<Double>, format: (Double) -> String) -> String {
        let low = format(range.lowerBound), high = format(range.upperBound)
        let value = low == high ? low : "\(low)–\(high)"
        return String(format: NSLocalizedString("Target %@", comment: "Home chart: label on the target band (1: value or range)"), value)
    }

    /// Room either side of a y label's number on its chip.
    static let labelChipPadding: CGFloat = 4

    /// A y label's chip matches what it sits on: the green target band when the label (drawn just
    /// above its gridline) is inside the band, otherwise the screen background.
    static func labelChipFill(for value: Double, targetRange: ClosedRange<Double>?, yDomain: ClosedRange<Double>) -> Color {
        labelSitsInTargetBand(value, targetRange: targetRange, yDomain: yDomain) ? HomeTheme.greenSoft : HomeTheme.ground
    }

    /// Whether the middle of a y label (about 2% of the chart's height above its gridline)
    /// falls inside the target range.
    static func labelSitsInTargetBand(_ value: Double, targetRange: ClosedRange<Double>?, yDomain: ClosedRange<Double>) -> Bool {
        guard let range = targetRange else { return false }
        let labelMiddle = value + (yDomain.upperBound - yDomain.lowerBound) * 0.02
        return range.contains(labelMiddle)
    }

    /// Two or three round values inside the y range (away from its edges) for the inside labels.
    private var yTicks: [Double] {
        let domain = yDomain
        let span = domain.upperBound - domain.lowerBound
        guard span > 0 else { return [] }
        let steps: [Double] = model.unit == .milligramsPerDeciliter ? [20, 25, 50, 100, 200] : [1, 2, 3, 5, 10]
        let step = steps.first { span / $0 <= 4 } ?? steps.last!
        let margin = span * 0.08
        var ticks: [Double] = []
        var v = (domain.lowerBound / step).rounded(.up) * step
        while v <= domain.upperBound - margin {
            if v >= domain.lowerBound + margin { ticks.append(v) }
            v += step
        }
        return ticks
    }

    /// "↑ 168 in 1 h 40 m": where the usual path heads, so a rebound after a low (or a drop
    /// after a high) is obvious before you act.
    private var tendencyText: String? {
        guard let outcome = model.outcome else { return nil }
        func duration(_ t: TimeInterval) -> String {
            let minutes = Int((t / 60 / 5).rounded()) * 5
            if minutes < 60 { return String(format: NSLocalizedString("%d min", comment: "Duration in minutes"), minutes) }
            let h = minutes / 60, m = minutes % 60
            return m == 0 ? String(format: NSLocalizedString("%d h", comment: "Duration in hours"), h)
                          : String(format: NSLocalizedString("%1$d h %2$d min", comment: "Duration in hours and minutes"), h, m)
        }
        switch outcome.tendency {
        case .rises(let to, let after):
            return String(format: NSLocalizedString("Usually ↑ %1$@ in %2$@", comment: "Home chart: usual path rises (1: value, 2: time)"), model.format(to), duration(after))
        case .falls(let to, let after):
            return String(format: NSLocalizedString("Usually ↓ %1$@ in %2$@", comment: "Home chart: usual path falls (1: value, 2: time)"), model.format(to), duration(after))
        case .steady:
            return NSLocalizedString("Usually steady", comment: "Home chart: usual path stays near the current value")
        }
    }

    /// The band with the median through it, matching how "usually next" is drawn.
    private var usuallyLegend: some View {
        HStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(HomeTheme.history.opacity(Self.outerBandOpacity)).frame(width: 16, height: 12)
                RoundedRectangle(cornerRadius: 2).fill(HomeTheme.history.opacity(Self.innerBandOpacity)).frame(width: 16, height: 6)
                Capsule().fill(HomeTheme.historyMedian).frame(width: 16, height: 1.5)
            }
            Text(NSLocalizedString("Usually next", comment: "Home chart legend: what usually happened next from moments like now"))
                .homeStyle(.label)
                .foregroundColor(HomeTheme.muted)
        }
        .accessibilityElement(children: .combine)
    }

    private func legend(color: Color, height: CGFloat, text: String) -> some View {
        HStack(spacing: 6) {
            Capsule().fill(color).frame(width: 14, height: height)
            Text(text).homeStyle(.label).foregroundColor(HomeTheme.muted)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Chart gestures

/// Set by the screenshot tests: ImageRenderer can't draw UIKit views, so the (invisible)
/// gesture layer is left out there.
private struct HomeStaticRenderKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var homeStaticRender: Bool {
        get { self[HomeStaticRenderKey.self] }
        set { self[HomeStaticRenderKey.self] = newValue }
    }
}

/// The chart's touch handling, in UIKit because SwiftUI can't let a sideways drag give way to
/// the screen's vertical scroll, or follow the point between two fingers as a pinch moves.
/// - Tap: stops a glide; otherwise nothing.
/// - Press and hold, then drag: reads values.
/// - Pinch: zooms time around the fingers (and two fingers sliding move through time).
/// - Sideways drag: moves through time, gliding on after a flick. Up/down drags scroll the screen.
struct HomeChartGestureView: UIViewRepresentable {
    enum Phase { case began, changed, ended }

    var onTap: () -> Void
    /// x in this view's coordinates.
    var onScrub: (Phase, CGFloat) -> Void
    /// Scale since the last call (>1 = fingers apart) and the x between the fingers.
    var onPinch: (Phase, CGFloat, CGFloat) -> Void
    /// Points moved since the last call (positive = right).
    var onPan: (Phase, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        let c = context.coordinator
        c.parent = self

        let tap = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tap(_:)))
        let press = UILongPressGestureRecognizer(target: c, action: #selector(Coordinator.press(_:)))
        press.minimumPressDuration = 0.25
        let pinch = UIPinchGestureRecognizer(target: c, action: #selector(Coordinator.pinch(_:)))
        let pan = UIPanGestureRecognizer(target: c, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = c
        [tap, press, pinch, pan].forEach(view.addGestureRecognizer)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.stopGlide(notify: false)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: HomeChartGestureView?
        private var lastPinchX: CGFloat = 0
        private var glide: CADisplayLink?
        private var glideVelocity: CGFloat = 0

        @objc func tap(_ g: UITapGestureRecognizer) {
            if g.state == .ended { stopGlide(); parent?.onTap() }
        }

        @objc func press(_ g: UILongPressGestureRecognizer) {
            let x = g.location(in: g.view).x
            switch g.state {
            case .began: stopGlide(); parent?.onScrub(.began, x)
            case .changed: parent?.onScrub(.changed, x)
            case .ended, .cancelled, .failed: parent?.onScrub(.ended, x)
            default: break
            }
        }

        @objc func pinch(_ g: UIPinchGestureRecognizer) {
            let x = g.location(in: g.view).x
            switch g.state {
            case .began:
                stopGlide()
                lastPinchX = x
                g.scale = 1
                parent?.onPinch(.began, 1, x)
            case .changed:
                // With one finger lifted the location jumps, so only follow while both are down.
                if g.numberOfTouches >= 2 {
                    parent?.onPan(.changed, x - lastPinchX)
                    parent?.onPinch(.changed, g.scale, x)
                }
                lastPinchX = x
                g.scale = 1
            case .ended, .cancelled, .failed:
                parent?.onPinch(.ended, 1, x)
            default: break
            }
        }

        @objc func pan(_ g: UIPanGestureRecognizer) {
            guard let view = g.view else { return }
            switch g.state {
            case .began:
                stopGlide(notify: false)
                parent?.onPan(.began, 0)
                fallthrough
            case .changed:
                parent?.onPan(.changed, g.translation(in: view).x)
                g.setTranslation(.zero, in: view)
            case .ended:
                startGlide(velocity: g.velocity(in: view).x)
            case .cancelled, .failed:
                parent?.onPan(.ended, 0)
            default: break
            }
        }

        // Keeps moving after a flick and slows down like a scroll view does.
        private func startGlide(velocity: CGFloat) {
            guard abs(velocity) > 80 else { parent?.onPan(.ended, 0); return }
            glideVelocity = velocity
            let link = CADisplayLink(target: self, selector: #selector(step(_:)))
            link.add(to: .main, forMode: .common)
            glide = link
        }

        @objc private func step(_ link: CADisplayLink) {
            let dt = CGFloat(link.targetTimestamp - link.timestamp)
            parent?.onPan(.changed, glideVelocity * dt)
            glideVelocity *= pow(0.135, dt)   // UIScrollView's normal deceleration
            if abs(glideVelocity) < 20 { stopGlide() }
        }

        func stopGlide(notify: Bool = true) {
            guard let link = glide else { return }
            link.invalidate()
            glide = nil
            if notify { parent?.onPan(.ended, 0) }
        }

        /// The sideways drag only starts when the finger moves more across than up or down.
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            return abs(v.x) > abs(v.y)
        }

        /// The screen's scroll waits for the sideways drag to decline, so the two never fight.
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard let scroll = other.view as? UIScrollView else { return false }
            return other === scroll.panGestureRecognizer
        }
    }
}

// MARK: - Tiles

struct HomeStatsView: View {
    @ObservedObject var model: HomeViewModel

    var body: some View {
        // A plain table: one row per stat, hairlines between rows, no header.
        VStack(spacing: 0) {
            HomeStatRow(title: NSLocalizedString("Insulin today", comment: "Home stats row: total insulin delivered since midnight"), value: model.insulinToday,
                        accessory: AnyView(insulinComparisonBadge), action: model.onInsulinTap)
            divider
            HomeStatRow(title: NSLocalizedString("Insulin active", comment: "Home stats row"), value: model.insulinOnBoard, action: model.onInsulinTap)
            divider
            HomeStatRow(title: NSLocalizedString("Carbs active", comment: "Home stats row"), value: model.carbsOnBoard, action: model.onCarbsTap)
            divider
            HomeStatRow(title: NSLocalizedString("Basal now", comment: "Home stats row"), value: model.basalRate, action: model.onInsulinTap)
            divider
            HomeStatRow(title: NSLocalizedString("Insulin left", comment: "Home stats row: insulin remaining in the pod or pump"), value: model.insulinSupply?.amountText,
                        valueColor: model.insulinSupply?.isLow == true ? HomeTheme.redText : HomeTheme.ink,
                        accessory: AnyView(expiryBadge), action: model.onPumpTap)
        }
        .padding(.vertical, 4)
    }

    /// Time until the pod expires; counts down by itself.
    @ViewBuilder
    private var expiryBadge: some View {
        if let supply = model.insulinSupply, supply.expiresAt != nil || supply.isStopped {
            TimelineView(.periodic(from: .now, by: 60)) { _ in
                let now = Date()
                Text(supply.expiryText(now: now) ?? "")
                    .homeStyle(.caption)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .foregroundColor(supply.isExpiryUrgent(now: now) ? HomeTheme.redText : HomeTheme.muted)
                    .padding(.horizontal, 8)
                    .frame(height: 22)
                    .background(Capsule().fill(HomeTheme.chipNeutral))
            }
        }
    }

    /// Today's insulin so far against a typical day by this time.
    @ViewBuilder
    private var insulinComparisonBadge: some View {
        if let c = model.insulinComparison {
            HStack(spacing: 3) {
                if !c.isTypical {
                    Image(systemName: c.percent > 0 ? "arrow.up" : "arrow.down")
                        .font(.system(size: 10, weight: .bold))
                }
                Text(c.isTypical
                     ? NSLocalizedString("Typical", comment: "Home insulin tile badge: about the same as usual")
                     : String(format: NSLocalizedString("%d%%", comment: "Home insulin tile badge: percent above or below typical (1: percent)"), abs(c.percent)))
                    .homeStyle(.caption)
            }
            .foregroundColor(c.isTypical ? HomeTheme.muted : HomeTheme.ink)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(HomeTheme.chipNeutral))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(c.isTypical
                ? NSLocalizedString("About typical for this time of day", comment: "")
                : String(format: c.percent > 0
                         ? NSLocalizedString("%d percent more than typical for this time of day", comment: "")
                         : NSLocalizedString("%d percent less than typical for this time of day", comment: ""), abs(c.percent)))
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(HomeTheme.separator)
            .frame(height: 1 / UIScreen.main.scale)
            .padding(.leading, HomeLayout.edge)
    }
}

/// A stat tile (insulin history screen): title, with an optional badge on the same line, over a value.
struct HomeTile: View {
    let title: String
    let value: String?
    var accessory: AnyView? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        Button(action: { action?() }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 6) {
                    Text(title)
                        .homeStyle(.label)
                        .foregroundColor(HomeTheme.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 0)
                    if let accessory = accessory {
                        accessory
                    }
                }
                .frame(minHeight: 22)
                Text(value ?? "--")
                    .homeStyle(.value)
                    .foregroundColor(HomeTheme.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, minHeight: 104, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
    }
}

/// One row of the stats table: name on the left; badge, value and a chevron on the right.
struct HomeStatRow: View {
    let title: String
    let value: String?
    var valueColor: Color = HomeTheme.ink
    var accessory: AnyView? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        Button(action: { action?() }) {
            HStack(spacing: 10) {
                Text(title)
                    .homeStyle(.rowTitle)
                    .foregroundColor(HomeTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                if let accessory = accessory {
                    accessory
                }
                Text(value ?? "--")
                    .homeStyle(.rowValue)
                    .foregroundColor(valueColor)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if action != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(HomeTheme.muted.opacity(0.6))
                }
            }
            .padding(.horizontal, HomeLayout.edge)
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .accessibilityElement(children: .combine)
    }
}
