//
//  HomeViews.swift
//  Loop
//
//  The redesigned home screen: a big glucose card, a 6-hour chart, and stat tiles.
//  Hosted in StatusTableViewController's rows; data arrives through HomeViewModel.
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
    static let chipNeutral = Color(uiColor: dynamic(0xF4F6FB, 0x262A35))
    static let blue = Color(uiColor: dynamic(0x2F6BFF, 0x6B95FF))
    static let blueSoft = Color(uiColor: dynamic(0xEEF3FF, 0x1E2A4A))
    static let coral = Color(uiColor: coralUI)
    static let coralSoft = Color(uiColor: dynamic(0xFFEDE8, 0x3A2018))
    static let coralText = Color(uiColor: dynamic(0xB5361E, 0xFF9C88))
    static let green = Color(uiColor: dynamic(0x0B9B72, 0x2FC896))
    static let greenSoft = Color(uiColor: dynamic(0xE3F5EE, 0x13302A))
    static let greenText = Color(uiColor: dynamic(0x076B50, 0x6FDDB6))
    static let amberSoft = Color(uiColor: dynamic(0xFFF3DC, 0x3A2E14))
    static let amberText = Color(uiColor: dynamic(0x8A5A00, 0xFFC864))
    static let redSoft = Color(uiColor: dynamic(0xFDE7EA, 0x3D1820))
    static let redText = Color(uiColor: dynamic(0xB0122E, 0xFF8A9C))
    static let prediction = Color(uiColor: dynamic(0x9AA9D6, 0x5D6A92))

    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .bold) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: 1)
    }
}

// MARK: - Model

struct HomeChartPoint: Identifiable, Equatable {
    var id: Date { date }
    let date: Date
    let value: Double
}

final class HomeViewModel: ObservableObject {
    enum RangeState { case below, inRange, above }

    // Glucose card
    /// What the big number shows: the Snack Nudge value while the nudge is active, else real.
    @Published var displayedGlucose: Double?
    /// Always the real latest reading.
    @Published var realGlucose: Double?
    @Published var glucoseDate: Date?
    @Published var trendSymbol: String?
    @Published var trendDescription: String?
    @Published var eventualDescription: String?
    @Published var rangeState: RangeState?
    @Published var nudgeActive = false

    // Chart
    @Published var glucose: [HomeChartPoint] = []
    @Published var predicted: [HomeChartPoint] = []
    @Published var nudge: [HomeChartPoint] = []
    @Published var targetRange: ClosedRange<Double>?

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

    func format(_ value: Double) -> String {
        if unit == .milligramsPerDeciliter {
            return String(Int(value.rounded()))
        }
        return String(format: "%.1f", value)
    }

    var unitLabel: String {
        unit == .milligramsPerDeciliter ? "mg/dL" : "mmol/L"
    }

    var chartWindow: ClosedRange<Date> {
        let now = Date()
        return now.addingTimeInterval(-3 * 3600)...now.addingTimeInterval(3 * 3600)
    }

    var yDomain: ClosedRange<Double> {
        let mgdl = unit == .milligramsPerDeciliter
        let window = chartWindow
        let values = (glucose + predicted + nudge).filter { window.contains($0.date) }.map(\.value)
            + [targetRange?.lowerBound, targetRange?.upperBound].compactMap { $0 }
        let step = mgdl ? 20.0 : 1.0
        let lo = ((values.min() ?? (mgdl ? 70 : 4)) - step) / step
        let hi = ((values.max() ?? (mgdl ? 180 : 10)) + step) / step
        return (lo.rounded(.down) * step)...(hi.rounded(.up) * step)
    }
}

// MARK: - Glucose card

struct HomeHeroView: View {
    @ObservedObject var model: HomeViewModel
    @State private var peekingReal = false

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

    private var shownValue: Double? {
        peekingReal ? model.realGlucose : model.displayedGlucose
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(greeting)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(HomeTheme.muted)

            HStack(alignment: .bottom) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(shownValue.map(model.format) ?? "--")
                        .font(HomeTheme.rounded(80, .heavy))
                        .monospacedDigit()
                        .foregroundColor(isStale ? HomeTheme.muted : HomeTheme.ink)
                        .contentTransition(.numericText())
                    Text(model.unitLabel)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(HomeTheme.muted)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityValue)
                .accessibilityHint(model.nudgeActive ? NSLocalizedString("Touch and hold to show your real glucose", comment: "Hint for the nudged glucose number") : "")
                .onLongPressGesture(minimumDuration: 0.3) {
                    guard model.nudgeActive else { return }
                    withAnimation(.easeInOut(duration: 0.2)) { peekingReal = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        withAnimation(.easeInOut(duration: 0.2)) { peekingReal = false }
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 6) {
                    if let trend = model.trendSymbol, !isStale {
                        Text(trend)
                            .font(HomeTheme.rounded(22, .bold))
                            .foregroundColor(HomeTheme.blue)
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(HomeTheme.blueSoft))
                            .accessibilityLabel(model.trendDescription ?? "")
                    }
                    if let date = model.glucoseDate {
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            Text(ageText(date))
                                .font(.system(size: 12))
                                .foregroundColor(isStale ? HomeTheme.redText : HomeTheme.muted)
                        }
                    }
                }
                .padding(.bottom, 6)
            }

            FlowChips(spacing: 8) {
                if peekingReal {
                    chip(NSLocalizedString("Real value", comment: "Chip shown while peeking at real glucose"), fg: HomeTheme.greenText, bg: HomeTheme.greenSoft)
                } else if let range = model.rangeState, !isStale {
                    switch range {
                    case .inRange: chip(NSLocalizedString("In range", comment: "Home range chip"), fg: HomeTheme.greenText, bg: HomeTheme.greenSoft)
                    case .above: chip(NSLocalizedString("Above range", comment: "Home range chip"), fg: HomeTheme.amberText, bg: HomeTheme.amberSoft)
                    case .below: chip(NSLocalizedString("Below range", comment: "Home range chip"), fg: HomeTheme.redText, bg: HomeTheme.redSoft)
                    }
                }
                if let eventual = model.eventualDescription {
                    chip(String(format: NSLocalizedString("Heading to %@", comment: "Home eventual glucose chip (1: value with unit)"), eventual), fg: HomeTheme.ink, bg: HomeTheme.chipNeutral)
                }
                if model.nudgeActive && !peekingReal {
                    chip(NSLocalizedString("Nudge", comment: "Home chip shown when snack nudge is active"), fg: HomeTheme.coralText, bg: HomeTheme.coralSoft, icon: "hand.raised.fill")
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .fill(HomeTheme.card)
                .shadow(color: HomeTheme.blue.opacity(0.08), radius: 16, y: 8)
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .onChange(of: model.nudgeActive) { active in
            if !active { peekingReal = false }
        }
    }

    private var accessibilityValue: String {
        guard let value = shownValue else { return NSLocalizedString("No glucose reading", comment: "") }
        var text = "\(model.format(value)) \(model.unitLabel)"
        if model.nudgeActive && !peekingReal {
            text += ", " + NSLocalizedString("nudge value", comment: "Accessibility suffix for nudged glucose")
        }
        return text
    }

    private func ageText(_ date: Date) -> String {
        let minutes = Int(Date().timeIntervalSince(date) / 60)
        if minutes < 1 { return NSLocalizedString("Just now", comment: "Glucose age") }
        return String(format: NSLocalizedString("%d min ago", comment: "Glucose age (1: minutes)"), minutes)
    }

    private func chip(_ text: String, fg: Color, bg: Color, icon: String? = nil) -> some View {
        HStack(spacing: 5) {
            if let icon { Image(systemName: icon).font(.system(size: 11, weight: .semibold)) }
            Text(text).font(.system(size: 13, weight: .semibold))
        }
        .foregroundColor(fg)
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Capsule().fill(bg))
    }
}

/// Wraps chips onto new lines when they don't fit.
private struct FlowChips: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxX, height: subviews.isEmpty ? 0 : y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - Chart

struct HomeGlucoseChartView: View {
    @ObservedObject var model: HomeViewModel

    var body: some View {
        let window = model.chartWindow
        let now = Date()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(NSLocalizedString("Glucose", comment: "Home chart title"))
                    .font(HomeTheme.rounded(17, .bold))
                    .foregroundColor(HomeTheme.ink)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(HomeTheme.muted)
            }
            .padding(.horizontal, 6)

            Chart {
                if let range = model.targetRange {
                    RectangleMark(xStart: .value("Start", window.lowerBound),
                                  xEnd: .value("End", window.upperBound),
                                  yStart: .value("Low", range.lowerBound),
                                  yEnd: .value("High", range.upperBound))
                        .foregroundStyle(HomeTheme.greenSoft)
                }

                RuleMark(x: .value("Now", now))
                    .foregroundStyle(HomeTheme.muted.opacity(0.35))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [2, 4]))

                ForEach(model.predicted.filter { window.contains($0.date) }) { p in
                    LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", "Prediction"))
                        .foregroundStyle(HomeTheme.prediction)
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, dash: [1, 6]))
                }

                ForEach(model.nudge.filter { window.contains($0.date) }) { p in
                    LineMark(x: .value("Time", p.date), y: .value("Glucose", p.value), series: .value("Line", "Nudge"))
                        .foregroundStyle(HomeTheme.coral.opacity(0.85))
                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
                        .interpolationMethod(.catmullRom)
                }

                ForEach(model.glucose.filter { window.contains($0.date) }) { p in
                    PointMark(x: .value("Time", p.date), y: .value("Glucose", p.value))
                        .foregroundStyle(HomeTheme.blue)
                        .symbolSize(30)
                }
            }
            .chartXScale(domain: window)
            .chartYScale(domain: model.yDomain)
            .chartLegend(.hidden)
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisValueLabel(format: .dateTime.hour())
                        .foregroundStyle(HomeTheme.muted)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine().foregroundStyle(HomeTheme.muted.opacity(0.12))
                    AxisValueLabel().foregroundStyle(HomeTheme.muted)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(NSLocalizedString("Glucose chart. Opens the prediction details.", comment: "Home chart accessibility label"))
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 30, style: .continuous).fill(HomeTheme.card))
        .contentShape(Rectangle())
        .onTapGesture { model.onChartTap() }
        .accessibilityAddTraits(.isButton)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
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
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(HomeTheme.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(value ?? "--")
                    .font(HomeTheme.rounded(20, .bold))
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
