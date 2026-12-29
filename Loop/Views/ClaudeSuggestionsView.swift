//
//  ClaudeSuggestionsView.swift
//  Loop
//
//  The Suggestions tab of the Claude screen: what's coming up, and cards for what to change before it
//  happens. Each card draws why timing matters: when the insulin change starts, when you'd feel it,
//  and when the event lands.
//

import SwiftUI
import UIKit

// MARK: - Look

extension AOAheadCard.Topic {
    var symbol: String {
        switch self {
        case .meal: return "fork.knife"
        case .exercise: return "bicycle"
        case .travel: return "airplane"
        case .sleep: return "moon.stars.fill"
        case .stress: return "bolt.heart.fill"
        case .alcohol: return "wineglass.fill"
        case .routine: return "calendar"
        case .other: return "sparkles"
        }
    }

    var gradient: LinearGradient {
        func c(_ hex: UInt32) -> Color {
            Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
        }
        let pair: (UInt32, UInt32)
        switch self {
        case .meal: pair = (0xFFA63D, 0xF0533A)
        case .exercise: pair = (0x2FC896, 0x0B8F8B)
        case .travel: pair = (0x56B8FF, 0x2F6BFF)
        case .sleep: pair = (0x7A7BFF, 0x3D3BB8)
        case .stress: pair = (0xFF7DA8, 0xC23B8E)
        case .alcohol: pair = (0xC879FF, 0x7A3BD1)
        case .routine: pair = (0x6B95FF, 0x3F5BD9)
        case .other: pair = (0x8A93A8, 0x5B6070)
        }
        return LinearGradient(colors: [c(pair.0), c(pair.1)], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

extension AOAheadCard.Source {
    var symbol: String {
        switch self {
        case .calendar: return "calendar"
        case .email: return "envelope.fill"
        case .location: return "mappin.and.ellipse"
        case .activity: return "figure.walk"
        case .glucose: return "drop.fill"
        case .habit: return "arrow.triangle.2.circlepath"
        case .memory: return "brain"
        }
    }
}

extension AOAheadCard {
    /// Less insulin is blue and more is coral, as in Decisions.
    var tint: Color { kind == .reminder ? HomeTheme.green : scale < 1 ? HomeTheme.blue : HomeTheme.coral }

    /// "Starts in 1 h 10 min", "Start now", "At 12:10".
    func countdown(_ now: Date) -> String {
        let minutes = Int((start.timeIntervalSince(now) / 60).rounded())
        if minutes <= 1 { return kind == .reminder ? "Now" : "Start now" }
        let lead = kind == .reminder ? "In" : "Starts in"
        if minutes < 60 { return "\(lead) \(minutes) min" }
        if minutes < 12 * 60 { return minutes % 60 == 0 ? "\(lead) \(minutes / 60) h" : "\(lead) \(minutes / 60) h \(minutes % 60) min" }
        let day = Calendar.current.isDate(start, inSameDayAs: now) ? "Today" : "Tomorrow"
        return "\(day) at \(SuggestionTime.short(start))"
    }
}

enum SuggestionTime {
    static func short(_ date: Date) -> String { DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short) }
}

/// Wraps chips onto as many lines as they need.
struct ChipFlow: Layout {
    var spacing: CGFloat = 6

    private func rows(_ subviews: Subviews, width: CGFloat) -> [(range: Range<Int>, height: CGFloat)] {
        var rows: [(range: Range<Int>, height: CGFloat)] = []
        var start = 0, x: CGFloat = 0, height: CGFloat = 0
        for i in subviews.indices {
            let size = subviews[i].sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width {
                rows.append((start..<i, height))
                start = i; x = 0; height = 0
            }
            x += size.width + spacing
            height = max(height, size.height)
        }
        if start < subviews.count { rows.append((start..<subviews.count, height)) }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 320
        let all = rows(subviews, width: width)
        return CGSize(width: width, height: all.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(all.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            var x = bounds.minX
            for i in row.range {
                let size = subviews[i].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }
}

// MARK: - The picture on a card

/// The change (solid block), when its insulin is felt (dashed curve, an hour or so later), and the
/// event it's for (the column behind).
struct SuggestionTimeline: View {
    let card: AOAheadCard
    let now: Date

    private var eventEnd: Date { card.eventEnd ?? card.eventStart.addingTimeInterval(45 * 60) }
    private var from: Date {
        let first = min(card.start, card.eventStart)
        return now < first && first.timeIntervalSince(now) < 75 * 60 ? now.addingTimeInterval(-10 * 60) : first.addingTimeInterval(-25 * 60)
    }
    private var to: Date { min(max(card.end.addingTimeInterval(100 * 60), eventEnd.addingTimeInterval(30 * 60)), from.addingTimeInterval(11 * 3600)) }

    /// Share of the change being felt at `t`: insulin action lags the change by its onset and peak.
    static func felt(_ t: Date, start: Date, end: Date) -> Double {
        func onBoard(_ since: Date) -> Double { t < since ? 1 : AOInsulinModel.onBoardFraction(after: t.timeIntervalSince(since)) }
        return max(0, onBoard(end) - onBoard(start))
    }

    var body: some View {
        VStack(spacing: 6) {
            Canvas { context, size in draw(context, size) }
                .frame(height: 104)
            HStack(spacing: 14) {
                key(dashed: false, text: "Insulin change")
                key(dashed: true, text: "When you feel it")
                Spacer(minLength: 0)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(card.percent) percent from \(SuggestionTime.short(card.start)) to \(SuggestionTime.short(card.end)). \(card.event) at \(SuggestionTime.short(card.eventStart)).")
    }

    private func key(dashed: Bool, text: String) -> some View {
        HStack(spacing: 5) {
            if dashed {
                Line().stroke(card.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 4])).frame(width: 16, height: 2)
            } else {
                RoundedRectangle(cornerRadius: 2).fill(card.tint.opacity(0.35)).frame(width: 12, height: 8)
            }
            Text(text).homeStyle(.caption).foregroundColor(HomeTheme.muted)
        }
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            var p = Path()
            p.move(to: CGPoint(x: rect.minX, y: rect.midY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            return p
        }
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize) {
        let plot = CGRect(x: 0, y: 24, width: size.width, height: size.height - 24 - 18)
        let span = max(to.timeIntervalSince(from), 1)
        func x(_ d: Date) -> CGFloat { plot.minX + plot.width * CGFloat(min(max(d.timeIntervalSince(from) / span, 0), 1)) }
        let less = card.scale < 1
        // 100% sits near the top when the change goes down, near the bottom when it goes up.
        let base = less ? plot.minY + 8 : plot.maxY - 8
        let depth = min(max(CGFloat(abs(card.scale - 1)) / 0.5, 0.35), 1) * (plot.height - 16)
        let level = less ? base + depth : base - depth

        // The event.
        let column = CGRect(x: x(card.eventStart), y: plot.minY, width: max(x(eventEnd) - x(card.eventStart), 6), height: plot.height)
        context.fill(Path(roundedRect: column, cornerRadius: 8), with: .color(HomeTheme.muted.opacity(0.13)))
        var name = context.resolve(Text(card.event).font(HomeType.font(.caption)).foregroundColor(HomeTheme.ink))
        name.shading = .color(HomeTheme.ink)
        let nameSize = name.measure(in: CGSize(width: size.width * 0.7, height: 18))
        let nameX = min(max(column.minX, 0), size.width - nameSize.width)
        context.draw(name, in: CGRect(x: nameX, y: 2, width: nameSize.width, height: 18))

        // Normal insulin.
        var line = Path()
        line.move(to: CGPoint(x: plot.minX, y: base)); line.addLine(to: CGPoint(x: plot.maxX, y: base))
        context.stroke(line, with: .color(HomeTheme.muted.opacity(0.35)), lineWidth: 1)

        // The change.
        let block = CGRect(x: x(card.start), y: min(base, level), width: max(x(card.end) - x(card.start), 4), height: abs(level - base))
        context.fill(Path(roundedRect: block, cornerRadius: 7), with: .linearGradient(
            Gradient(colors: [card.tint.opacity(0.18), card.tint.opacity(0.42)]),
            startPoint: CGPoint(x: 0, y: base), endPoint: CGPoint(x: 0, y: level)))
        if block.width > 40, block.height > 18 {
            context.draw(Text("\(card.percent)%").font(HomeType.font(.label)).foregroundColor(HomeTheme.ink), at: CGPoint(x: block.midX, y: block.midY))
        }

        // When it's felt.
        var curve = Path()
        let steps = 80
        let peak = max((0...steps).map { Self.felt(from.addingTimeInterval(span * Double($0) / Double(steps)), start: card.start, end: card.end) }.max() ?? 1, 0.01)
        for i in 0...steps {
            let t = from.addingTimeInterval(span * Double(i) / Double(steps))
            let y = base + (level - base) * CGFloat(Self.felt(t, start: card.start, end: card.end) / peak)
            let point = CGPoint(x: x(t), y: y)
            if i == 0 { curve.move(to: point) } else { curve.addLine(to: point) }
        }
        context.stroke(curve, with: .color(card.tint), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round, dash: [1, 5]))

        // Now.
        if now > from, now < to {
            let dot = CGRect(x: x(now) - 4, y: base - 4, width: 8, height: 8)
            context.fill(Path(ellipseIn: dot.insetBy(dx: -2, dy: -2)), with: .color(HomeTheme.card))
            context.fill(Path(ellipseIn: dot), with: .color(HomeTheme.ink))
        }

        // Times, skipping any that would touch the one before.
        var edge = -CGFloat.infinity
        for date in [card.start, card.eventStart, card.end, eventEnd].sorted() where date <= to {
            let label = context.resolve(Text(SuggestionTime.short(date)).font(HomeType.font(.caption)).foregroundColor(HomeTheme.muted))
            let w = label.measure(in: CGSize(width: 90, height: 18)).width
            let left = min(max(x(date) - w / 2, 0), size.width - w)
            guard left > edge + 8 else { continue }
            context.draw(label, in: CGRect(x: left, y: size.height - 16, width: w, height: 16))
            edge = left + w
        }
    }
}

// MARK: - Card

struct SuggestionCard: View {
    let card: AOAheadCard
    let now: Date
    var replaces: AOAssistantPlan?
    var onAccept: () -> Void = {}
    var onDismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: card.topic.symbol)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 44, height: 44)
                    .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(card.topic.gradient))
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.countdown(now)).homeStyle(.label).foregroundColor(card.tint)
                    Text(card.title)
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(HomeTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                if card.kind == .adjust {
                    HStack(spacing: 2) {
                        Image(systemName: card.scale < 1 ? "arrow.down" : "arrow.up").font(.system(size: 13, weight: .bold))
                        Text("\(card.percent)%").font(HomeType.font(.value)).monospacedDigit()
                    }
                    .foregroundColor(card.tint)
                    .fixedSize()
                }
            }

            if card.kind == .adjust {
                SuggestionTimeline(card: card, now: now)
            }

            Text(card.why)
                .homeStyle(.body)
                .foregroundColor(HomeTheme.ink)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            ChipFlow {
                ForEach(Array(card.evidence.enumerated()), id: \.offset) { _, e in
                    HStack(spacing: 5) {
                        Image(systemName: e.source.symbol).font(.system(size: 10, weight: .semibold))
                        Text(e.text).homeStyle(.caption).lineLimit(1)
                    }
                    .foregroundColor(HomeTheme.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(HomeTheme.chipNeutral))
                }
                if card.confidence == .low {
                    Text("A hunch").homeStyle(.caption).foregroundColor(HomeTheme.muted)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .overlay(Capsule().stroke(HomeTheme.separator, lineWidth: 1))
                }
            }

            if let replaces {
                Label("Replaces your \(AODecisionEngine.percent(replaces.scale)) plan at \(SuggestionTime.short(replaces.start))", systemImage: "arrow.triangle.swap")
                    .font(HomeType.font(.label))
                    .foregroundColor(HomeTheme.muted)
            }
            if let result = card.result {
                Text(result).homeStyle(.label).foregroundColor(HomeTheme.redText).fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button(action: onAccept) {
                    Text(card.kind == .adjust ? "Add plan" : "Remind me")
                        .homeStyle(.button)
                        .foregroundColor(HomeTheme.ground)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(Capsule().fill(HomeTheme.ink))
                }
                Button(action: onDismiss) {
                    Text("Not now")
                        .homeStyle(.button)
                        .foregroundColor(HomeTheme.ink)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(Capsule().fill(HomeTheme.chipNeutral))
                }
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
    }
}

/// A card you've said yes to: small, with a way back.
struct SuggestionPlannedRow: View {
    let card: AOAheadCard
    let now: Date
    var onUndo: () -> Void = {}

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: card.topic.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(card.topic.gradient))
            VStack(alignment: .leading, spacing: 2) {
                Text(card.title).homeStyle(.body).foregroundColor(HomeTheme.ink).lineLimit(1)
                Text(card.kind == .adjust ? "\(card.percent)%, \(AOOutlookCenter.window(card, now: now))" : "Reminder at \(SuggestionTime.short(card.start))")
                    .homeStyle(.label).foregroundColor(HomeTheme.muted)
            }
            Spacer(minLength: 4)
            Button("Undo", action: onUndo)
                .font(HomeType.font(.label))
                .foregroundColor(HomeTheme.muted)
                .buttonStyle(.plain)
                .padding(8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
    }
}

/// How a finished plan went: the glucose range during it and the 2 hours after, against 70–180.
struct SuggestionOutcomeRow: View {
    let card: AOAheadCard
    let outcome: AOAheadCard.Outcome

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(card.title).homeStyle(.body).foregroundColor(HomeTheme.ink).lineLimit(1)
                Spacer(minLength: 8)
                Text("\(Int(outcome.low.rounded()))–\(Int(outcome.high.rounded()))").font(HomeType.font(.rowValue)).foregroundColor(HomeTheme.ink).monospacedDigit()
            }
            Canvas { context, size in
                func x(_ mgdl: Double) -> CGFloat { size.width * CGFloat((min(max(mgdl, 40), 300) - 40) / 260) }
                context.fill(Path(roundedRect: CGRect(x: 0, y: 2, width: size.width, height: 4), cornerRadius: 2), with: .color(HomeTheme.separator))
                context.fill(Path(roundedRect: CGRect(x: x(70), y: 2, width: x(180) - x(70), height: 4), cornerRadius: 2), with: .color(HomeTheme.green.opacity(0.35)))
                let good = outcome.low >= 70 && outcome.high <= 180
                context.fill(Path(roundedRect: CGRect(x: x(outcome.low), y: 0, width: max(x(outcome.high) - x(outcome.low), 8), height: 8), cornerRadius: 4),
                             with: .color(outcome.low < 70 ? HomeTheme.redText : good ? HomeTheme.green : HomeTheme.coral))
            }
            .frame(height: 8)
            Text("\(card.percent)% · \(card.start.formatted(.dateTime.weekday(.abbreviated).hour().minute()))").homeStyle(.caption).foregroundColor(HomeTheme.muted)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
    }
}

/// What a kind of outing usually does: a little curve from the start, up to the usual rise and back.
struct OutingPatternRow: View {
    let pattern: AOOutingLog.Pattern

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: pattern.kind.symbol).font(.system(size: 14, weight: .semibold)).foregroundColor(HomeTheme.ink)
                .frame(width: 34, height: 34).background(Circle().fill(HomeTheme.chipNeutral))
            VStack(alignment: .leading, spacing: 2) {
                Text(pattern.kind.name).homeStyle(.body).foregroundColor(HomeTheme.ink)
                Text("\(pattern.count)×, peaks \(AOOutingLog.hours(pattern.peakAfter)) in").homeStyle(.label).foregroundColor(HomeTheme.muted)
            }
            Spacer(minLength: 8)
            Canvas { context, size in
                let tall = min(max(pattern.rise / 120, 0.08), 1), peak = size.width * CGFloat(min(max(pattern.peakAfter / 300, 0.2), 0.8))
                let floor = size.height - 3, top = floor - (size.height - 6) * CGFloat(tall)
                var p = Path()
                p.move(to: CGPoint(x: 2, y: floor))
                p.addCurve(to: CGPoint(x: peak, y: top), control1: CGPoint(x: peak * 0.5, y: floor), control2: CGPoint(x: peak * 0.6, y: top))
                p.addCurve(to: CGPoint(x: size.width - 2, y: floor - 2), control1: CGPoint(x: peak + (size.width - peak) * 0.4, y: top), control2: CGPoint(x: peak + (size.width - peak) * 0.6, y: floor - 2))
                context.stroke(p, with: .color(tint), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
            }
            .frame(width: 64, height: 30)
            Text("\(pattern.rise >= 0 ? "+" : "")\(Int(pattern.rise.rounded()))").font(HomeType.font(.rowValue)).foregroundColor(tint).monospacedDigit()
                .frame(minWidth: 40, alignment: .trailing)
        }
    }

    private var tint: Color { pattern.under70 * 2 > pattern.count ? HomeTheme.blue : pattern.over180 * 2 >= pattern.count ? HomeTheme.coral : HomeTheme.green }
}

// MARK: - The hours ahead

/// The next 12 hours at a glance: events as dots, plans and suggested changes as bars.
struct SuggestionDayRibbon: View {
    let events: [AOUpcomingEvent]
    let cards: [AOAheadCard]
    let now: Date

    private var coming: [AOUpcomingEvent] {
        events.filter { !$0.allDay && $0.end > now && $0.start < now.addingTimeInterval(12 * 3600) }.sorted { $0.start < $1.start }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Canvas { context, size in
                let span: TimeInterval = 12 * 3600
                func x(_ d: Date) -> CGFloat { size.width * CGFloat(min(max(d.timeIntervalSince(now) / span, 0), 1)) }
                let y: CGFloat = 20
                context.fill(Path(roundedRect: CGRect(x: 0, y: y - 3, width: size.width, height: 6), cornerRadius: 3), with: .color(HomeTheme.chipNeutral))
                for c in cards where c.kind == .adjust && c.end > now && c.start < now.addingTimeInterval(span) {
                    let r = CGRect(x: x(c.start), y: y - 5, width: max(x(c.end) - x(c.start), 10), height: 10)
                    if c.status == .accepted {
                        context.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(c.tint))
                    } else {
                        context.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(HomeTheme.card))
                        context.fill(Path(roundedRect: r, cornerRadius: 5), with: .color(c.tint.opacity(0.25)))
                        context.stroke(Path(roundedRect: r.insetBy(dx: 0.75, dy: 0.75), cornerRadius: 4), with: .color(c.tint), style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                    }
                }
                for e in coming {
                    let c = CGRect(x: min(max(x(max(e.start, now)) - 5, 0), size.width - 10), y: y - 5, width: 10, height: 10)
                    context.fill(Path(ellipseIn: c.insetBy(dx: -2, dy: -2)), with: .color(HomeTheme.card))
                    context.fill(Path(ellipseIn: c), with: .color(HomeTheme.ink))
                }
                // An hour label every 3 hours.
                let cal = Calendar.current
                let first = cal.nextDate(after: now.addingTimeInterval(20 * 60), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? now
                for i in 0..<4 {
                    let hour = first.addingTimeInterval(Double(i) * 3 * 3600)
                    let label = context.resolve(Text(hour.formatted(.dateTime.hour())).font(HomeType.font(.caption)).foregroundColor(HomeTheme.muted))
                    let w = label.measure(in: CGSize(width: 80, height: 16)).width
                    let left = min(max(x(hour) - w / 2, 0), size.width - w)
                    context.draw(label, in: CGRect(x: left, y: 36, width: w, height: 16))
                }
            }
            .frame(height: 54)
            if coming.isEmpty {
                Text("Nothing in your calendar for the next 12 hours").homeStyle(.label).foregroundColor(HomeTheme.muted)
            } else {
                ForEach(coming.prefix(3), id: \.id) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(e.start <= now ? "Now" : SuggestionTime.short(e.start)).homeStyle(.label).foregroundColor(HomeTheme.muted).monospacedDigit()
                            .frame(width: 66, alignment: .leading)
                        Text(e.title).homeStyle(.body).foregroundColor(HomeTheme.ink).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
    }
}

// MARK: - The tab

/// Everything the tab shows, as plain values, so it can be rendered without the app running.
struct SuggestionsContent: View {
    var now: Date
    var cards: [AOAheadCard]
    var events: [AOUpcomingEvent] = []
    var showsRibbon = true
    var facts: [String] = []
    /// "At the movies", when you are.
    var outing: AOOuting?
    var patterns: [AOOutingLog.Pattern] = []
    var status: String?
    var usage: String?
    var error: String?
    var isLooking = false
    var connected: [(symbol: String, on: Bool)] = []
    var replaces: (AOAheadCard) -> AOAssistantPlan? = { _ in nil }
    var onAccept: (String) -> Void = { _ in }
    var onDismiss: (String) -> Void = { _ in }
    var onLook: () -> Void = {}
    var onSettings: () -> Void = {}
    @State private var showsFacts = false

    private var open: [AOAheadCard] { cards.filter { $0.isOpen(at: now) }.sorted { $0.start < $1.start } }
    private var planned: [AOAheadCard] {
        cards.filter { $0.status == .accepted && ($0.kind == .adjust ? $0.end : $0.start) > now }.sorted { $0.start < $1.start }
    }
    private var finished: [(card: AOAheadCard, outcome: AOAheadCard.Outcome)] {
        cards.compactMap { c in c.outcome.map { (card: c, outcome: $0) } }.sorted { $0.card.start > $1.card.start }.prefix(4).map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sources
            if let outing { here(outing) }
            if showsRibbon { SuggestionDayRibbon(events: events, cards: open + planned, now: now) }
            if let error {
                Text(error).homeStyle(.body).foregroundColor(HomeTheme.redText).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(open) { card in
                SuggestionCard(card: card, now: now, replaces: replaces(card), onAccept: { onAccept(card.id) }, onDismiss: { onDismiss(card.id) })
                    .transition(.asymmetric(insertion: .scale(scale: 0.96).combined(with: .opacity), removal: .opacity))
            }
            if open.isEmpty && error == nil { empty }
            if !planned.isEmpty {
                heading("Planned")
                ForEach(planned) { card in SuggestionPlannedRow(card: card, now: now, onUndo: { onDismiss(card.id) }) }
            }
            if !finished.isEmpty {
                heading("How it went")
                ForEach(finished, id: \.card.id) { SuggestionOutcomeRow(card: $0.card, outcome: $0.outcome) }
            }
            if !patterns.isEmpty {
                heading("What going out does to you")
                VStack(spacing: 14) { ForEach(patterns.prefix(5)) { OutingPatternRow(pattern: $0) } }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
            }
            if !facts.isEmpty { learned }
            footer
        }
    }

    private func here(_ o: AOOuting) -> some View {
        HStack(spacing: 10) {
            Image(systemName: o.kind.symbol).font(.system(size: 14, weight: .semibold)).foregroundColor(HomeTheme.blue)
            Text(o.kind.here).homeStyle(.body).foregroundColor(HomeTheme.ink)
            if let name = o.name { Text(name).homeStyle(.label).foregroundColor(HomeTheme.muted).lineLimit(1) }
            Spacer(minLength: 4)
            ForEach(AOOuting.Source.allCases.filter { o.sources.contains($0) }, id: \.self) { s in
                Image(systemName: s == .location ? "mappin.and.ellipse" : s == .email ? "envelope.fill" : "calendar")
                    .font(.system(size: 11, weight: .semibold)).foregroundColor(HomeTheme.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.blueSoft))
    }

    private func heading(_ text: String) -> some View {
        Text(text).homeStyle(.label).foregroundColor(HomeTheme.muted).padding(.top, 6).padding(.leading, 4)
    }

    private var sources: some View {
        Button(action: onSettings) {
            HStack(spacing: 8) {
                ForEach(Array(connected.enumerated()), id: \.offset) { _, s in
                    Image(systemName: s.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(s.on ? HomeTheme.greenInk : HomeTheme.muted.opacity(0.7))
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(s.on ? HomeTheme.greenSoft : HomeTheme.chipNeutral))
                }
                Spacer()
                let off = connected.filter { !$0.on }.count
                Text(off == 0 ? "Sources" : "Connect \(off) more").homeStyle(.label).foregroundColor(off == 0 ? HomeTheme.muted : HomeTheme.blue)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundColor(HomeTheme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Sources and settings")
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: isLooking ? "sparkles" : "checkmark.circle")
                .font(.system(size: 26, weight: .medium))
                .foregroundColor(HomeTheme.green)
            Text(isLooking ? "Looking ahead…" : "Nothing to change").font(.system(size: 17, weight: .semibold)).foregroundColor(HomeTheme.ink)
            Text(isLooking ? "Reading your day" : "Claude will put a card here, and tell you, when something coming up is worth getting ahead of.")
                .homeStyle(.body).foregroundColor(HomeTheme.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
        .padding(.horizontal, 24)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
    }

    private var learned: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { withAnimation(.easeInOut(duration: 0.2)) { showsFacts.toggle() } } label: {
                HStack {
                    Label("What Claude has learned about your days", systemImage: "arrow.triangle.2.circlepath").font(HomeType.font(.label))
                    Spacer()
                    Image(systemName: showsFacts ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(HomeTheme.muted)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsFacts {
                ForEach(facts, id: \.self) { fact in
                    Text(fact).homeStyle(.body).foregroundColor(HomeTheme.ink).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
    }

    private var footer: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                if let status { Text(status).homeStyle(.caption).foregroundColor(HomeTheme.muted).fixedSize(horizontal: false, vertical: true) }
                if let usage { Text(usage).homeStyle(.caption).foregroundColor(HomeTheme.muted) }
            }
            Spacer(minLength: 12)
            Button(action: onLook) {
                Text(isLooking ? "Looking…" : "Look again").homeStyle(.label).foregroundColor(isLooking ? HomeTheme.muted : HomeTheme.blue)
            }
            .buttonStyle(.plain)
            .disabled(isLooking)
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }
}

@MainActor
struct ClaudeSuggestionsView: View {
    @ObservedObject private var center = AOOutlookCenter.shared
    @State private var showingSettings = false

    var body: some View {
        // Redrawn every 30 seconds so countdowns stay right; costs nothing beyond that.
        TimelineView(.periodic(from: .now, by: 30)) { timeline in
            ScrollView {
                Group {
                    if center.settings.isOn { content(timeline.date) } else { intro }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .refreshable { await center.tick(manual: true) }
        }
        .sheet(isPresented: $showingSettings) { ClaudeSuggestionsSettings() }
        .task { await center.tick(evenIfRecent: true) }
        .animation(.easeInOut(duration: 0.25), value: center.state.suggestions)
    }

    private func content(_ now: Date) -> some View {
        let s = center.settings
        let used = AOTokenBook.ledger.usage([.suggestions, .habits], on: now, calendar: .current)
        let looks = AOTokenBook.ledger.usage([.suggestions], on: now, calendar: .current).calls
        var status: String?
        if let run = center.state.run, run.date > .distantPast {
            status = "Last look \(SuggestionTime.short(run.date))" + (center.state.because.map { ", because of \($0)" } ?? "") + ". Kept until something changes."
        }
        return SuggestionsContent(
            now: now, cards: center.state.suggestions, events: center.events, showsRibbon: s.calendar, facts: center.state.study?.facts ?? [],
            outing: AOOutingLog.current(center.outings.log, now: now, locationKnown: s.location && center.location.isAuthorized),
            patterns: AOOutingLog.patterns(center.outings.log),
            status: status, usage: "\(looks) of \(s.budget.looks) looks today, \(SuggestionUsage.tokens(used.tokens)) tokens, \(SuggestionUsage.dollars(used.cost))",
            error: center.state.error, isLooking: center.isLooking,
            connected: [("calendar", s.calendar && AOCalendarSource.isAuthorized), ("envelope.fill", center.isGmailConnected),
                        ("mappin.and.ellipse", s.location && center.location.isAuthorized), ("figure.walk", s.activity)],
            replaces: { center.replaced(by: $0) },
            onAccept: { id in Task { await center.accept(id) } }, onDismiss: { center.dismiss($0) },
            onLook: { Task { await center.tick(manual: true) } }, onSettings: { showingSettings = true })
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "sparkles").font(.system(size: 22, weight: .semibold)).foregroundColor(.white)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(AOAheadCard.Topic.travel.gradient))
            Text("Get ahead of your glucose").font(.system(size: 24, weight: .bold)).foregroundColor(HomeTheme.ink)
            Text("Insulin takes an hour or more to show up. Claude looks at what's coming (rides, dinners, flights, long days sitting) and suggests a change early enough to matter. Nothing happens until you tap.")
                .homeStyle(.body).foregroundColor(HomeTheme.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Button { center.turnOn(); showingSettings = true } label: {
                Text("Turn on suggestions").homeStyle(.button).foregroundColor(HomeTheme.ground)
                    .frame(maxWidth: .infinity, minHeight: 50).background(Capsule().fill(HomeTheme.ink))
            }
            .buttonStyle(.plain)
            .disabled(!AOClaudeKeychain.hasKey)
            Text(AOClaudeKeychain.hasKey ? "You choose what Claude can see next. Uses your Anthropic key, with a daily limit."
                 : "First add your Anthropic API key in Settings → Adaptive Adjustments → Claude.")
                .homeStyle(.label).foregroundColor(HomeTheme.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(HomeTheme.card))
        .padding(.top, 12)
    }
}

enum SuggestionUsage {
    static func tokens(_ n: Int) -> String { n < 1000 ? "\(n)" : "\(Int((Double(n) / 1000).rounded()))k" }
    static func dollars(_ d: Double) -> String { d == 0 ? "$0" : d < 0.01 ? "under 1¢" : d < 1 ? "\(Int((d * 100).rounded()))¢" : String(format: "$%.2f", d) }
}

// MARK: - Settings

@MainActor
struct ClaudeSuggestionsSettings: View {
    @ObservedObject private var center = AOOutlookCenter.shared
    @Environment(\.dismiss) private var dismiss
    @State private var blocked: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    source("Calendar", "calendar", on: center.settings.calendar && AOCalendarSource.isAuthorized, set: setCalendar)
                    source("Location", "mappin.and.ellipse", on: center.settings.location && center.location.isAuthorized, set: setLocation)
                    source("Movement", "figure.walk", on: center.settings.activity) { on in center.update { $0.activity = on } }
                    NavigationLink { GmailSetupView() } label: {
                        HStack {
                            Label("Gmail", systemImage: "envelope.fill")
                            Spacer()
                            Text(center.isGmailConnected ? "On" : "Set up").foregroundColor(.secondary)
                        }
                    }
                } header: { Text("What Claude looks at") } footer: {
                    Text("Calendar includes every account on this iPhone (add Google in Settings → Apps → Calendar). Location: choose “Always” so arriving somewhere counts. Coordinates stay on this phone; Claude only gets words like “Home”, “Work” or a café's name. Event titles, places and matching email previews are sent to Anthropic with your key.")
                }

                Section {
                    Toggle("Tell me in time", isOn: binding(\.notifications))
                } footer: { Text("A notification 20 minutes before a change should start, for all but hunches. Quiet from 11 pm to 6 am.") }

                Section {
                    Picker("Daily limit", selection: binding(\.budget)) {
                        ForEach(AOOutlookBudget.allCases) { b in Text("\(b.name) (\(b.looks) looks)").tag(b) }
                    }
                    Picker("Model", selection: binding(\.model)) {
                        ForEach(AOOutlookPrompt.models, id: \.id) { Text($0.name).tag($0.id) }
                    }
                } header: { Text("Tokens") } footer: {
                    Text("Your phone watches for changes for free and keeps the cards until something new comes up; only then does Claude look again. Nights are quiet unless you're out. Haiku costs about a twentieth of Sonnet. Every few days your main Claude model studies the last two weeks once, and later looks reuse its notes.")
                }

                usage

                if let study = center.state.study {
                    Section {
                        ForEach(study.facts, id: \.self) { Text($0).font(.subheadline) }
                    } header: { Text("Learned \(study.date.formatted(.relative(presentation: .named)))") }
                }

                let recent = center.outings.log.filter { $0.start < Date() }.suffix(15).reversed()
                if !recent.isEmpty {
                    Section {
                        ForEach(Array(recent)) { o in
                            HStack {
                                Label(o.name ?? o.kind.name, systemImage: o.kind.symbol).lineLimit(1)
                                Spacer(minLength: 8)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text(o.start.formatted(.dateTime.month(.abbreviated).day())).font(.caption)
                                    if let r = o.response { Text("\(Int(r.start)) to \(Int(r.peak))").font(.caption.monospacedDigit()) }
                                }
                                .foregroundColor(.secondary)
                            }
                            .swipeActions { Button("Not right", role: .destructive) { center.removeOuting(o) } }
                        }
                    } header: { Text("Outings") } footer: {
                        Text("Worked out on this phone from tickets, your calendar and where you were, with your glucose from the start to its peak. Swipe one away if it's wrong.")
                    }
                }

                Section {
                    if center.settings.location { Button("Forget places", role: .destructive) { center.location.forgetPlaces() } }
                    if center.settings.isOn {
                        Button("Turn off suggestions", role: .destructive) { center.turnOff(); dismiss() }
                    }
                }
            }
            .navigationTitle("Suggestions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert("\(blocked ?? "This") access is off for Loop", isPresented: Binding(get: { blocked != nil }, set: { if !$0 { blocked = nil } })) {
                Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) } }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Allow it in the iPhone's Settings, then turn it on here.") }
        }
    }

    private func setCalendar(_ on: Bool) {
        guard on else { return center.update { $0.calendar = false } }
        Task {
            let allowed = await center.connectCalendar()
            if !allowed { blocked = "Calendar" }
        }
    }

    private func setLocation(_ on: Bool) {
        guard on else { return center.update { $0.location = false } }
        let mayAsk = center.connectLocation()
        if !mayAsk { blocked = "Location" }
    }

    private var usage: some View {
        let ledger = AOTokenBook.ledger, now = Date()
        return Section {
            ForEach(AOTokenLedger.Purpose.allCases, id: \.self) { p in
                let u = ledger.usage([p], on: now, calendar: .current)
                if u.calls > 0 {
                    HStack {
                        Text(p.name)
                        Spacer()
                        Text("\(u.calls)×, \(SuggestionUsage.tokens(u.tokens)), \(SuggestionUsage.dollars(u.cost))").foregroundColor(.secondary).monospacedDigit()
                    }
                }
            }
            if let average = ledger.averageCost(before: now, calendar: .current) {
                HStack { Text("Average day"); Spacer(); Text(SuggestionUsage.dollars(average)).foregroundColor(.secondary) }
            }
        } header: { Text("Used today (calls, tokens, estimated cost)") }
    }

    private func source(_ name: String, _ symbol: String, on: Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: set)) { Label(name, systemImage: symbol) }
    }

    private func binding<T>(_ path: WritableKeyPath<AOOutlookCenter.Settings, T>) -> Binding<T> {
        Binding(get: { center.settings[keyPath: path] }, set: { v in center.update { $0[keyPath: path] = v } })
    }
}

/// Google only lets apps read Gmail through a registered client, so this uses one of your own.
@MainActor
struct GmailSetupView: View {
    @ObservedObject private var center = AOOutlookCenter.shared
    @State private var clientID = AOGmailSource.clientID ?? ""
    @State private var isConnecting = false
    @State private var copied = false

    var body: some View {
        List {
            if center.isGmailConnected {
                Section {
                    Label("Connected", systemImage: "checkmark.circle.fill").foregroundColor(HomeTheme.greenInk)
                    Button("Disconnect", role: .destructive) { Task { await center.disconnectGmail() } }
                } footer: { privacy }
            } else {
                Section {
                    step(1, "Create a Google project just for you, with user type Personal.", link: "https://console.cloud.google.com/auth/overview/personal")
                    step(2, "In that project, turn on the Gmail API.", link: "https://console.cloud.google.com/apis/library/gmail.googleapis.com")
                    VStack(alignment: .leading, spacing: 8) {
                        step(3, "Create a client of type iOS with this bundle ID.", link: "https://console.cloud.google.com/auth/clients")
                        Button {
                            UIPasteboard.general.string = Bundle.main.bundleIdentifier
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : Bundle.main.bundleIdentifier ?? "", systemImage: copied ? "checkmark" : "doc.on.doc").font(.footnote.monospaced())
                        }
                        .buttonStyle(.borderless)
                    }
                    Text("4. Paste the client ID here and sign in.")
                    TextField("….apps.googleusercontent.com", text: $clientID)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(isConnecting ? "Signing in…" : "Sign in with Google") {
                        isConnecting = true
                        Task { await center.connectGmail(clientID: clientID); isConnecting = false }
                    }
                    .disabled(isConnecting || clientID.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: { Text("One-time setup, about 5 minutes") } footer: { privacy }
            }
            if let error = center.mailError {
                Section { Text(error).foregroundColor(HomeTheme.redText) }
            }
        }
        .navigationTitle("Gmail")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var privacy: some View {
        Text("Read only. Loop searches for emails that look like plans (reservations, tickets, deliveries, invitations) and sends only their sender, subject and preview line, plus the time and place from a ticket, to Claude, at most \(AOMailFilter.maxSent) at a time. Codes, banking, medical and password emails are skipped on the phone. The sign-in stays in this phone's Keychain.")
    }

    private func step(_ n: Int, _ text: String, link: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text("\(n). \(text)")
            Spacer(minLength: 8)
            if let url = URL(string: link) { Link("Open", destination: url) }
        }
    }
}
