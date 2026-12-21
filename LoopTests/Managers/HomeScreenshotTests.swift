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
            circle("slider.horizontal.3")
            circle("gearshape.fill")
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
