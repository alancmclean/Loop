//
//  StatusChartsManager.swift
//  Loop
//
//  Copyright © 2019 LoopKit Authors. All rights reserved.
//

import Foundation
import LoopKit
import LoopUI
import LoopKitUI
import SwiftCharts
import HealthKit


class StatusChartsManager: ChartsManager {
    enum ChartIndex: Int, CaseIterable {
        case glucose
        case iob
        case dose
        case cob
    }

    let glucose: PredictedGlucoseChart
    private var lastGlucoseValues: [GlucoseValue] = []
    private var lastPredictedGlucoseValues: [GlucoseValue] = []
    private var snackNudgeState: (showing: Bool, baseDisplayRange: ClosedRange<HKQuantity>?) = (false, nil)
    /// Wraps `glucose` so press-and-hold readouts can be turned off while the Snack Nudge line shows.
    private let glucoseTouchGate: GlucoseChartTouchGate
    let iob: IOBChart
    let dose: DoseChart
    let cob: COBChart

    init(colors: ChartColorPalette, settings: ChartSettings, traitCollection: UITraitCollection) {
        let glucose = PredictedGlucoseChart(predictedGlucoseBounds: FeatureFlags.predictedGlucoseChartClampEnabled ? .default : nil,
                                            yAxisStepSizeMGDLOverride: FeatureFlags.predictedGlucoseChartClampEnabled ? 40 : nil)
        let iob = IOBChart()
        let dose = DoseChart()
        let cob = COBChart()
        let glucoseTouchGate = GlucoseChartTouchGate(chart: glucose)
        self.glucose = glucose
        self.glucoseTouchGate = glucoseTouchGate
        self.iob = iob
        self.dose = dose
        self.cob = cob

        super.init(colors: colors, settings: settings, charts: ChartIndex.allCases.map({ (index) -> ChartProviding in
            switch index {
            case .glucose:
                return glucoseTouchGate
            case .iob:
                return iob
            case .dose:
                return dose
            case .cob:
                return cob
            }
        }), traitCollection: traitCollection)
    }
}

extension StatusChartsManager {
    func setGlucoseValues(_ glucoseValues: [GlucoseValue]) {
        lastGlucoseValues = glucoseValues
        glucose.setGlucoseValues(glucoseValues)
        invalidateChart(atIndex: ChartIndex.glucose.rawValue)
    }

    func setPredictedGlucoseValues(_ glucoseValues: [GlucoseValue]) {
        lastPredictedGlucoseValues = glucoseValues
        glucose.setPredictedGlucoseValues(glucoseValues)
        invalidateChart(atIndex: ChartIndex.glucose.rawValue)
    }

    var snackNudgeShowing: Bool { snackNudgeState.showing }

    /// Draws (or clears) the display-only Snack Nudge line. Pass [] to hide it.
    ///
    /// While it shows:
    /// - press-and-hold readouts on the glucose chart are off, so a nudge value can never be
    ///   read out as a number (the chart's touch cache would otherwise include it);
    /// - the y-axis is widened so the line isn't cut off.
    /// Showing or hiding resets the chart and restores the real values, which drops any
    /// cached line or touch readout from the previous state.
    func setSnackNudgeValues(_ values: [GlucoseValue]) {
        let showing = values.count > 1
        if showing != snackNudgeState.showing {
            if snackNudgeState.baseDisplayRange == nil {
                snackNudgeState.baseDisplayRange = glucose.glucoseDisplayRange
            }
            glucose.didReceiveMemoryWarning()
            glucose.setGlucoseValues(lastGlucoseValues)
            glucose.setPredictedGlucoseValues(lastPredictedGlucoseValues)
            glucoseTouchGate.touchReadoutEnabled = !showing
            snackNudgeState.showing = showing
            if !showing {
                glucose.glucoseDisplayRange = snackNudgeState.baseDisplayRange
            }
        }
        if showing {
            glucose.setAlternatePredictedGlucoseValues(values)
            if let base = snackNudgeState.baseDisplayRange,
               let top = values.max(by: { $0.quantity < $1.quantity })?.quantity,
               top > base.upperBound {
                glucose.glucoseDisplayRange = base.lowerBound...top
            } else {
                glucose.glucoseDisplayRange = snackNudgeState.baseDisplayRange
            }
        }
        invalidateChart(atIndex: ChartIndex.glucose.rawValue)
    }

    func setAlternatePredictedGlucoseValues(_ glucoseValues: [GlucoseValue]) {
        glucose.setAlternatePredictedGlucoseValues(glucoseValues)
        invalidateChart(atIndex: ChartIndex.glucose.rawValue)
    }

    func glucoseChart(withFrame frame: CGRect) -> Chart? {
        return chart(atIndex: ChartIndex.glucose.rawValue, frame: frame)
    }

    var targetGlucoseSchedule: GlucoseRangeSchedule? {
        get {
            return glucose.targetGlucoseSchedule
        }
        set {
            glucose.targetGlucoseSchedule = newValue
            invalidateChart(atIndex: ChartIndex.glucose.rawValue)
        }
    }

    var preMealOverride: TemporaryScheduleOverride? {
        get {
            return glucose.preMealOverride
        }
        set {
            glucose.preMealOverride = newValue
            invalidateChart(atIndex: ChartIndex.glucose.rawValue)
        }
    }

    var scheduleOverride: TemporaryScheduleOverride? {
        get {
            return glucose.scheduleOverride
        }
        set {
            glucose.scheduleOverride = newValue
            invalidateChart(atIndex: ChartIndex.glucose.rawValue)
        }
    }
}

extension StatusChartsManager {
    func setIOBValues(_ iobValues: [InsulinValue]) {
        iob.setIOBValues(iobValues)
        invalidateChart(atIndex: ChartIndex.iob.rawValue)
    }

    func iobChart(withFrame frame: CGRect) -> Chart? {
        return chart(atIndex: ChartIndex.iob.rawValue, frame: frame)
    }
}


extension StatusChartsManager {
    func setDoseEntries(_ doseEntries: [DoseEntry]) {
        dose.doseEntries = doseEntries
        invalidateChart(atIndex: ChartIndex.dose.rawValue)
    }

    func doseChart(withFrame frame: CGRect) -> Chart? {
        return chart(atIndex: ChartIndex.dose.rawValue, frame: frame)
    }
}


extension StatusChartsManager {
    func setCOBValues(_ cobValues: [CarbValue]) {
        cob.setCOBValues(cobValues)
        invalidateChart(atIndex: ChartIndex.cob.rawValue)
    }

    func cobChart(withFrame frame: CGRect) -> Chart? {
        return chart(atIndex: ChartIndex.cob.rawValue, frame: frame)
    }
}


/// Forwards to the glucose chart, optionally withholding the gesture recognizer so no
/// press-and-hold readout is built.
private final class GlucoseChartTouchGate: ChartProviding {
    let chart: PredictedGlucoseChart
    var touchReadoutEnabled = true

    init(chart: PredictedGlucoseChart) {
        self.chart = chart
    }

    func didReceiveMemoryWarning() {
        chart.didReceiveMemoryWarning()
    }

    var endDate: Date? {
        return chart.endDate
    }

    func generate(withFrame frame: CGRect,
                  xAxisModel: ChartAxisModel,
                  xAxisValues: [ChartAxisValue],
                  axisLabelSettings: ChartLabelSettings,
                  guideLinesLayerSettings: ChartGuideLinesLayerSettings,
                  colors: ChartColorPalette,
                  chartSettings: ChartSettings,
                  labelsWidthY: CGFloat,
                  gestureRecognizer: UIGestureRecognizer?,
                  traitCollection: UITraitCollection) -> Chart {
        return chart.generate(withFrame: frame,
                              xAxisModel: xAxisModel,
                              xAxisValues: xAxisValues,
                              axisLabelSettings: axisLabelSettings,
                              guideLinesLayerSettings: guideLinesLayerSettings,
                              colors: colors,
                              chartSettings: chartSettings,
                              labelsWidthY: labelsWidthY,
                              gestureRecognizer: touchReadoutEnabled ? gestureRecognizer : nil,
                              traitCollection: traitCollection)
    }
}
