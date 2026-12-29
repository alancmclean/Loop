//
//  HomeScreenshotTests.swift
//  LoopTests
//
//  Renders the home screen's SwiftUI views with sample data to PNGs, so changes can be
//  looked at without installing a build. Runs only when SNAPSHOT_DIR is set (the compile
//  check sets it through TEST_RUNNER_SNAPSHOT_DIR and publishes the images).
//
//  This is the home content as one stack at iPhone size. The real screen hosts these
//  views in table rows with a UIKit action bar floating over the bottom, drawn here as a
//  look-alike so spacing can be judged.
//

import XCTest
import SwiftUI
import UIKit
import HealthKit
@testable import Loop

@MainActor
final class HomeScreenshotTests: XCTestCase {

    private struct Scenario {
        let name: String
        let scheme: ColorScheme
        let unit: HKUnit
        let bolus: HomeBolusState
        let historyDays: Int
    }

    func testRenderHomeScreenshots() throws {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("SNAPSHOT_DIR not set")
        }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let scenarios = [
            Scenario(name: "01-light", scheme: .light, unit: .milligramsPerDeciliter, bolus: .idle, historyDays: 30),
            Scenario(name: "02-dark", scheme: .dark, unit: .milligramsPerDeciliter, bolus: .idle, historyDays: 30),
            Scenario(name: "03-bolusing", scheme: .light, unit: .milligramsPerDeciliter, bolus: .delivering(delivered: 1.35, total: 3.2), historyDays: 30),
            Scenario(name: "04-mmol-dark", scheme: .dark, unit: .millimolesPerLiter, bolus: .idle, historyDays: 30),
        ]

        for scenario in scenarios {
            let model = Self.sampleModel(unit: scenario.unit, bolus: scenario.bolus, historyDays: scenario.historyDays)
            let screen = HomeScreenshotScreen(model: model)
                .environment(\.colorScheme, scenario.scheme)
                .environment(\.homeStaticRender, true)
            let renderer = ImageRenderer(content: screen)
            renderer.scale = 3
            let image = try XCTUnwrap(renderer.uiImage, "Couldn't render \(scenario.name)")
            let bits = image.cgImage.map { "\($0.bitsPerComponent) bits per component" } ?? "no bitmap"
            let data = try XCTUnwrap(Self.png(image), "Couldn't encode \(scenario.name): \(image.size) at \(image.scale)x, \(bits)")
            try data.write(to: folder.appendingPathComponent("\(scenario.name).png"))
        }
    }

    /// The Suggestions tab of the Claude screen with a sample day, light and dark.
    func testRenderSuggestions() throws {
        guard let dir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("SNAPSHOT_DIR not set")
        }
        let folder = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        // 15:20 on a fixed day, whatever the clock says.
        let day = Calendar.current.startOfDay(for: Date())
        func at(_ hour: Double) -> Date { day.addingTimeInterval(hour * 3600) }
        func card(_ key: String, _ topic: AOAheadCard.Topic, _ title: String, _ why: String, event: String, _ eventStart: Double, _ eventEnd: Double, start: Double, end: Double,
                  scale: Double, kind: AOAheadCard.Kind = .adjust, confidence: AOAheadCard.Confidence = .high, evidence: [AOAheadCard.Evidence] = [],
                  status: AOAheadCard.Status = .new, outcome: AOAheadCard.Outcome? = nil) -> AOAheadCard {
            AOAheadCard(id: key, key: key, kind: kind, topic: topic, title: title, why: why, event: event, eventStart: at(eventStart), eventEnd: at(eventEnd),
                        start: at(start), end: at(end), scale: scale, confidence: confidence, evidence: evidence, createdAt: at(15), status: status, outcome: outcome)
        }
        let cards = [
            card("ride", .exercise, "Ease off before your ride home", "You usually leave around 5:45 PM on office days. Starting now means the insulin has faded by the time you're pedalling.",
                 event: "Ride home", 17.75, 18.3, start: 16.4, end: 18.3, scale: 0.7,
                 evidence: [.init(source: .location, text: "At Work since 8:50 AM"), .init(source: .activity, text: "Rode in this morning"), .init(source: .habit, text: "Rides home at 5:45 PM")]),
            card("dinner", .stress, "Late workshop, lots of sitting", "Three hours of sitting has pushed you up on past workshop days. A little more insulin early keeps it flat.",
                 event: "Planning workshop", 19, 21.5, start: 18.5, end: 21, scale: 1.1, confidence: .low, evidence: [.init(source: .calendar, text: "Workshop 7:00–9:30 PM")]),
            card("lilia", .meal, "Bolus early for Lilia", "Your table is at 9:45 PM. Bolusing 15 to 20 minutes before you eat takes the edge off a pasta spike.",
                 event: "Dinner at Lilia", 21.75, 23, start: 21.4, end: 21.65, scale: 1, kind: .reminder, confidence: .medium, evidence: [.init(source: .email, text: "Resy: Lilia, 9:45 PM")]),
            card("flight", .travel, "Flight to Chicago", "", event: "Flight", 23.2, 25, start: 22, end: 25, scale: 1.1, status: .accepted),
            card("yesterday", .exercise, "Morning ride", "", event: "Ride", -16, -15, start: -17, end: -15, scale: 0.65, status: .accepted, outcome: .init(low: 84, high: 152, shareAbove180: 0)),
        ]
        let events = [AOUpcomingEvent(id: "1", title: "1:1 with Dana", location: nil, start: at(16), end: at(16.5), allDay: false),
                      AOUpcomingEvent(id: "2", title: "Planning workshop", location: nil, start: at(19), end: at(21.5), allDay: false),
                      AOUpcomingEvent(id: "3", title: "Dinner at Lilia", location: nil, start: at(21.75), end: at(23), allDay: false)]
        for (name, scheme) in [("05-suggestions-light", ColorScheme.light), ("06-suggestions-dark", ColorScheme.dark)] {
            let content = SuggestionsContent(
                now: at(15.33), cards: cards, events: events, facts: ["Rides home around 17:45 on office days"],
                outing: AOOuting(id: "o", kind: .cafe, name: "Devoción", start: at(15), end: at(16), sources: [.location]),
                patterns: [.init(kind: .cinema, count: 3, rise: 74, peakAfter: 110, over180: 2, under70: 0), .init(kind: .bar, count: 4, rise: 22, peakAfter: 60, over180: 0, under70: 3)],
                status: "Last look 3:20 PM, because of a new part of the day. Kept until something changes.", usage: "6 of 18 looks today, 27k tokens, 1¢",
                connected: [("calendar", true), ("envelope.fill", false), ("mappin.and.ellipse", true), ("figure.walk", true)])
                .padding(16)
                .frame(width: 393)
                .background(HomeTheme.ground)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: content)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.uiImage, "Couldn't render \(name)")
            let data = try XCTUnwrap(Self.png(image), "Couldn't encode \(name)")
            try data.write(to: folder.appendingPathComponent("\(name).png"))
        }
    }

    /// PNG data for a rendered image. ImageRenderer sometimes hands back a bitmap the PNG encoder
    /// rejects (seen in CI on 21 Dec 2026: "zlib error", "No IDATs written", nil data), so if the
    /// direct encode fails, the image is redrawn into an ordinary opaque 8-bit sRGB bitmap and
    /// encoded from that. The pixels are the same; only the storage format changes.
    private static func png(_ image: UIImage) -> Data? {
        if let data = image.pngData() { return data }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        format.preferredRange = .standard
        let data = UIGraphicsImageRenderer(size: image.size, format: format).pngData { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return data.isEmpty ? nil : data
    }

    // MARK: - Sample data

    /// Deterministic noise so images only change when the code does.
    private struct Noise {
        var state: UInt64
        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(1 << 53) * 2 - 1
        }
    }

    /// A day's shape in mg/dL by minute of day: overnight flat, breakfast and dinner rises.
    private static func shape(_ minuteOfDay: Double, day: Int, noise: inout Noise) -> Double {
        func bump(_ center: Double, _ height: Double, _ width: Double) -> Double {
            height * exp(-pow((minuteOfDay - center) / width, 2))
        }
        let base = 112 + 8 * sin(Double(day) * 0.9)
        let meals = bump(8.5 * 60, 55 + 20 * noise.next(), 70) + bump(13 * 60, 35 + 15 * noise.next(), 60)
            + bump(19.5 * 60, 70 + 25 * noise.next(), 80)
        return max(55, base + meals + 10 * noise.next())
    }

    private static func sampleModel(unit: HKUnit, bolus: HomeBolusState, historyDays: Int) -> HomeViewModel {
        let model = HomeViewModel()
        model.unit = unit
        let convert: (Double) -> Double = { mgdl in
            unit == .milligramsPerDeciliter ? mgdl : HKQuantity(unit: .milligramsPerDeciliter, doubleValue: mgdl).doubleValue(for: unit)
        }

        let calendar = Calendar.current
        let now = Date()
        let dayStart = calendar.startOfDay(for: now)
        var noise = Noise(state: 42)

        // Past 90 days, 5-minute readings.
        var past: [AOGlucosePoint] = []
        for day in 1...90 {
            guard let start = calendar.date(byAdding: .day, value: -day, to: dayStart) else { continue }
            for step in 0..<288 {
                let minute = Double(step * 5)
                past.append(AOGlucosePoint(date: start.addingTimeInterval(minute * 60), mgdl: shape(minute, day: day, noise: &noise)))
            }
        }
        past.sort { $0.date < $1.date }

        // Today: the last 3 hours running a little above typical, rising now.
        var today: [HomeChartPoint] = []
        for step in stride(from: 36, through: 0, by: -1) {
            let date = now.addingTimeInterval(-Double(step) * 5 * 60 - 120)
            let minute = date.timeIntervalSince(calendar.startOfDay(for: date)) / 60
            let value = shape(minute, day: 0, noise: &noise) + 18 + Double(36 - step) * 0.6
            today.append(HomeChartPoint(date: date, value: convert(value)))
        }
        model.glucose = today
        let last = today.last!
        model.currentGlucose = last.value
        model.glucoseDate = last.date
        model.trendSymbol = "↗︎"
        model.trendDescription = "Rising"

        // Prediction: up a bit, then back toward target.
        model.predicted = (0...36).map { i in
            let t = Double(i) / 36
            let mgdl = HKQuantity(unit: unit, doubleValue: last.value).doubleValue(for: .milligramsPerDeciliter)
            return HomeChartPoint(date: last.date.addingTimeInterval(Double(i) * 5 * 60),
                                  value: convert(mgdl + 25 * sin(t * .pi * 0.8) - 40 * t * t))
        }
        model.targetRange = convert(100)...convert(120)

        // Usually next: matched against the sample past days.
        let recent = model.glucose
            .map { AOGlucosePoint(date: $0.date, mgdl: HKQuantity(unit: unit, doubleValue: $0.value).doubleValue(for: .milligramsPerDeciliter)) }
            .sorted { $0.date < $1.date }
        if let situation = HomeOutcome.situation(from: recent) {
            model.outcome = HomeOutcome.build(points: past, situation: situation, convert: convert)
        }

        model.bolus = bolus
        model.lastBolus = HomeLastBolus(units: 4.5, date: now.addingTimeInterval(-95 * 60))
        model.insulinToday = "18.4 U"
        model.insulinComparison = HomeInsulinComparison(today: 18.4, typical: 15.6)
        model.insulinOnBoard = "2.35 U"
        model.carbsOnBoard = "24 g"
        model.basalRate = "0.85 U/hr"
        // A pod with most of its life left; while bolusing, one that's nearly empty and past its expiry.
        if case .idle = bolus {
            model.insulinSupply = HomeInsulinSupply(amount: .moreThan(50), expiresAt: now.addingTimeInterval(38.5 * 3600), stopsAt: now.addingTimeInterval(46.5 * 3600))
        } else {
            model.insulinSupply = HomeInsulinSupply(amount: .units(8.3), expiresAt: now.addingTimeInterval(-2.5 * 3600), stopsAt: now.addingTimeInterval(5.5 * 3600 + 30))
        }
        return model
    }
}

/// The home rows stacked at iPhone 16/17 size (393 x 852 pt), with the action bar on top.
private struct HomeScreenshotScreen: View {
    @ObservedObject var model: HomeViewModel

    var body: some View {
        ZStack(alignment: .bottom) {
            HomeTheme.ground
            VStack(spacing: 0) {
                Color.clear.frame(height: 62) // status bar / Dynamic Island
                HomeHeroView(model: model)
                // Like the app: the chart fills what the other rows and the action bar leave.
                HomeGlucoseChartView(model: model)
                    .frame(maxHeight: .infinity)
                HomeStatsView(model: model)
                Color.clear.frame(height: 50 + 24 + 34) // action bar inset + home indicator
            }
            actionBar
                .padding(.horizontal, 20)
                .padding(.bottom, 34)
        }
        .frame(width: 393, height: 852)
    }

    /// Look-alike of the UIKit action bar in StatusTableViewController.
    private var actionBar: some View {
        HStack(spacing: 8) {
            pill("Carbs", fill: Color(uiColor: HomeTheme.carbsUI), text: .white)
            pill("Bolus", fill: HomeTheme.ink, text: HomeTheme.ground)
            Spacer()
            circle("sparkles")
            circle("ellipsis")
        }
        .frame(height: 50)
    }

    private func pill(_ title: String, fill: Color, text: Color) -> some View {
        Text(title)
            .homeStyle(.button)
            .foregroundColor(text)
            .padding(.horizontal, 22)
            .frame(minWidth: 104, minHeight: 50)
            .background(Capsule().fill(fill))
    }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 20, weight: .semibold))
            .foregroundColor(HomeTheme.ink)
            .frame(width: 50, height: 50)
            .padding(.leading, 2)
    }
}
