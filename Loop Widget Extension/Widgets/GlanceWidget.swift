//
//  GlanceWidget.swift
//  Loop Widget Extension
//
//  Current glucose, active insulin and today's steps. Display only.
//

import HealthKit
import LoopCore
import LoopKit
import SwiftUI
import WidgetKit

@available(iOS 16.1, *)
struct GlanceWidgetEntryView: View {

    @Environment(\.widgetFamily) private var widgetFamily

    var entry: StatusWidgetTimelineProvider.Entry

    var body: some View {
        Group {
            if widgetFamily == .systemSmall {
                VStack(alignment: .leading, spacing: 0) {
                    glucose(size: 40)
                    Spacer(minLength: 8)
                    HStack(alignment: .top, spacing: 8) {
                        insulin(size: 17)
                        steps(size: 17)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 16) {
                    glucose(size: 56)
                    VStack(alignment: .leading, spacing: 12) {
                        insulin(size: 24)
                        steps(size: 24)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .widgetBackground()
    }

    // MARK: - Glucose

    /// Nil once the reading is too old to act on, so an old number never looks current.
    private var freshGlucose: GlucoseValue? {
        entry.glucoseIsStale ? nil : entry.currentGlucose
    }

    private var glucoseText: String {
        guard let glucose = freshGlucose, let unit = entry.unit else { return "---" }
        return NumberFormatter.glucoseFormatter(for: unit).string(from: glucose.quantity.doubleValue(for: unit)) ?? "---"
    }

    private func glucose(size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 4) {
                Text(glucoseText)
                    .font(.system(size: size, weight: .bold, design: .rounded))
                    .widgetAccentable()
                if freshGlucose != nil, !entry.contextIsStale, let trend = trendImageName {
                    Image(systemName: trend)
                        .font(.system(size: size * 0.45, weight: .semibold))
                }
            }
            .foregroundColor(entry.glucoseStatusIsStale ? .secondary : .primary)

            HStack(spacing: 4) {
                if let unit = entry.unit {
                    Text(unit.localizedShortUnitString)
                }
                if let glucose = freshGlucose {
                    Text(glucose.startDate, style: .time)
                }
            }
            .font(.system(size: 13))
            .foregroundColor(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var trendImageName: String? {
        switch entry.sensor?.trendType {
        case .upUpUp, .upUp:
            return "arrow.up"
        case .up:
            return "arrow.up.right"
        case .flat:
            return "arrow.right"
        case .down:
            return "arrow.down.right"
        case .downDown, .downDownDown:
            return "arrow.down"
        case .none:
            return nil
        }
    }

    // MARK: - Active insulin and steps

    private func insulin(size: CGFloat) -> some View {
        stat(
            label: LocalizedString("Active", comment: "Glance widget label for active insulin"),
            value: entry.freshActiveInsulin.map { units in
                // Adding 0 turns a rounded -0 into 0
                let rounded = (units * 100).rounded() / 100 + 0
                return rounded.formatted(.number.precision(.fractionLength(2))) + " U"
            },
            color: Color("insulin"),
            size: size
        )
    }

    private func steps(size: CGFloat) -> some View {
        stat(
            label: LocalizedString("Steps", comment: "Glance widget label for steps today"),
            value: entry.currentStepsToday.map { $0.formatted(.number) },
            color: Color("fresh"),
            size: size
        )
    }

    private func stat(label: String, value: String?, color: Color, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(color)
            Text(value ?? "---")
                .font(.system(size: size, weight: .semibold, design: .rounded))
                .foregroundColor(value == nil ? .secondary : .primary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@available(iOS 16.1, *)
struct GlanceWidget: Widget {
    let kind: String = "GlanceWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: StatusWidgetTimelineProvider()) { entry in
            GlanceWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Glucose, Insulin & Steps")
        .description("See your current glucose, active insulin and steps today.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}
