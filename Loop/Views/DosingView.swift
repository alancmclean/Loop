//
//  DosingView.swift
//  Loop
//
//  One place for how Loop doses: which algorithm, one strength level, auto-tune, and what each
//  level means in your own numbers and results. Everything else is under Fine-tune.
//

import SwiftUI
import LoopKit
import LoopKitUI

final class DosingViewModel: ObservableObject {
    @Published var strength = DosingStrengthSettings.current
    @Published var mode = OrefDosingSettings.stored.mode
    @Published var confirmOpenAPS = false
    @Published var preview: DosingStrengthPreview.Inputs?
    let manager: AdaptiveOverrideManager?
    private var observers: [NSObjectProtocol] = []

    init(manager: AdaptiveOverrideManager?) {
        self.manager = manager
        refresh()
        observers.append(NotificationCenter.default.addObserver(forName: .dosingStrengthDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        })
    }

    deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

    func refresh() {
        strength = DosingStrengthSettings.current
        mode = OrefDosingSettings.stored.mode
        preview = manager?.dosingStrengthPreviewInputs()
    }

    var openAPS: Bool { mode == .active }

    func setLevel(_ level: Int) {
        var s = DosingStrengthSettings.current
        s.setLevel(level, reason: "Set by you.", automatic: false)
        DosingStrengthSettings.current = s
        strength = s
    }

    func setAutoTune(_ on: Bool) {
        var s = DosingStrengthSettings.current
        s.autoTune = on
        DosingStrengthSettings.current = s
        strength = s
    }

    func setMode(_ newMode: OrefDosingSettings.Mode) {
        var s = OrefDosingSettings.stored
        s.mode = newMode
        OrefDosingSettings.stored = s
        mode = newMode
    }
}

struct DosingView: View {
    @StateObject private var viewModel: DosingViewModel
    @Binding var automaticDosingStrategy: AutomaticDosingStrategy

    init(manager: AdaptiveOverrideManager?, automaticDosingStrategy: Binding<AutomaticDosingStrategy>) {
        _viewModel = StateObject(wrappedValue: DosingViewModel(manager: manager))
        _automaticDosingStrategy = automaticDosingStrategy
    }

    var body: some View {
        List {
            algorithmSection
            strengthSection
            if viewModel.strength.isManaged {
                autoTuneSection
            }
            resultsSection
            if let manager = viewModel.manager {
                Section(footer: Text("Exercise, sleep, site changes and your time-of-day patterns. Works with either algorithm.")) {
                    NavigationLink(destination: AdaptiveOverrideView(manager: manager)) {
                        Label("Adapts to your day", systemImage: "waveform.path.ecg")
                    }
                }
            }
            Section(footer: Text("Adjusts a little after you pay at a coffee shop or restaurant, and offers to log it and bolus.")) {
                NavigationLink(destination: FoodPurchasesView()) {
                    Label("Food purchases", systemImage: "creditcard")
                }
            }
            fineTuneSection
        }
        .insetGroupedListStyle()
        .navigationTitle("Dosing")
        .onAppear { viewModel.refresh() }
        .alert(isPresented: $viewModel.confirmOpenAPS) {
            Alert(title: Text("Let OpenAPS dose?"),
                  message: Text("OpenAPS (Trio's algorithm) will do all automatic dosing and the bolus calculator, at the same strength level. Your limits still apply. Running it side by side for a week first lets you check its decisions."),
                  primaryButton: .destructive(Text("Switch")) { viewModel.setMode(.active) },
                  secondaryButton: .cancel())
        }
    }

    // MARK: Algorithm

    private var algorithmSection: some View {
        Section(header: Text("Algorithm")) {
            Picker("Algorithm", selection: Binding(get: { viewModel.openAPS }, set: { wantsOpenAPS in
                if wantsOpenAPS && !viewModel.openAPS { viewModel.confirmOpenAPS = true }
                else if !wantsOpenAPS { viewModel.setMode(.off) }
            })) {
                Text("Loop").tag(false)
                Text("OpenAPS").tag(true)
            }
            .pickerStyle(.segmented)
            if !viewModel.openAPS {
                Toggle("Run OpenAPS side by side", isOn: Binding(get: { viewModel.mode == .shadow },
                                                                set: { viewModel.setMode($0 ? .shadow : .off) }))
            }
        }
    }

    // MARK: Strength

    private var strengthSection: some View {
        Section(header: Text("Strength"),
                footer: Text(viewModel.strength.isManaged
                             ? "How firmly \(viewModel.openAPS ? "OpenAPS" : "Loop") brings highs down. Your basal, ISF, carb ratio, targets and limits don't change."
                             : "You've changed settings under Fine-tune by hand, so strength and auto-tune are leaving them alone.")) {
            if viewModel.strength.isManaged {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(DosingStrength.title(viewModel.strength.level)).font(.title2.bold())
                        Spacer()
                        if viewModel.strength.autoTune {
                            Label("Auto", systemImage: "wand.and.stars").font(.footnote).foregroundColor(.accentColor)
                        }
                    }
                    Text(DosingStrength.summary(viewModel.strength.level)).font(.subheadline).foregroundColor(.secondary)
                    levelBar
                }
                .padding(.vertical, 6)

                if let inputs = viewModel.preview {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("At \(Int(DosingStrengthPreview.exampleGlucose)) mg/dL with nothing on board:")
                            .font(.footnote.bold())
                        ForEach(Array(DosingStrength.levels), id: \.self) { level in
                            HStack(alignment: .top) {
                                Text(DosingStrength.title(level))
                                    .font(.footnote)
                                    .fontWeight(level == viewModel.strength.level ? .bold : .regular)
                                    .frame(width: 72, alignment: .leading)
                                Text(DosingStrengthPreview.describe(level: level, openAPS: viewModel.openAPS, inputs: inputs))
                                    .font(.footnote)
                                    .foregroundColor(level == viewModel.strength.level ? .primary : .secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            } else {
                HStack {
                    Text("Custom")
                    Spacer()
                    Text("Set by hand").foregroundColor(.secondary)
                }
                Button("Use \(DosingStrength.title(viewModel.strength.level)) instead") {
                    viewModel.setLevel(viewModel.strength.level)
                }
            }
        }
    }

    private var levelBar: some View {
        HStack(spacing: 6) {
            ForEach(Array(DosingStrength.levels), id: \.self) { level in
                let selected = level == viewModel.strength.level
                Button {
                    viewModel.setLevel(level)
                } label: {
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(level <= viewModel.strength.level ? Color.accentColor : Color(.systemGray5))
                            .frame(height: 8 + CGFloat(level) * 4)
                        Text("\(level)").font(.caption2).foregroundColor(selected ? .primary : .secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(DosingStrength.title(level))\(selected ? ", selected" : "")"))
            }
        }
        .frame(height: 44, alignment: .bottom)
    }

    // MARK: Auto-tune

    private var autoTuneSection: some View {
        Section(header: Text("Auto-tune"),
                footer: Text("Aims at highs. Every morning it checks your last few days: when more than 8% of the time is above 180 and lows stay under 4%, it steps up one level (at most every 2 days). It only steps down for heavy lows (more than 6% below 70, or 1% below 54), and only goes below Balanced for lows under 54. You get a notification each time.")) {
            Toggle("Adjust strength for me", isOn: Binding(get: { viewModel.strength.autoTune }, set: { viewModel.setAutoTune($0) }))
            ForEach(viewModel.strength.changes.prefix(4)) { change in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(DosingStrength.title(change.from)) → \(DosingStrength.title(change.to))")
                    Text("\(change.date, style: .date) · \(change.reason)")
                        .font(.footnote).foregroundColor(.secondary)
                }
            }
        }
    }

    // MARK: Results

    @ViewBuilder
    private var resultsSection: some View {
        let outcomes = viewModel.strength.outcomes()
        if !outcomes.isEmpty {
            Section(header: Text("Your results by level"),
                    footer: Text("Daily averages from your CGM over the last \(viewModel.strength.days.count) days. Other things change too (food, activity, settings), so look for big differences.")) {
                ForEach(outcomes.keys.sorted(), id: \.self) { level in
                    if let o = outcomes[level] {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(DosingStrength.title(level)) · \(o.days) day\(o.days == 1 ? "" : "s")")
                            Text("\(pct(o.inRange)) in range · \(pct(o.low)) low · \(pct(o.high)) high")
                                .font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: Fine-tune

    private var fineTuneSection: some View {
        Section(header: Text("Fine-tune"),
                footer: Text(viewModel.strength.isManaged ? "For experienced users. Changing a setting the strength level controls switches to Custom." : "")) {
            NavigationLink("OpenAPS settings", destination: OrefDosingView())
            if FeatureFlags.automaticBolusEnabled {
                NavigationLink("Loop dosing strategy", destination: DosingStrategySelectionView(automaticDosingStrategy: Binding(
                    get: { automaticDosingStrategy },
                    set: { newValue in
                        automaticDosingStrategy = newValue
                        DosingStrengthSettings.switchToCustom()
                    })))
            }
            if FeatureFlags.allowAlgorithmExperiments {
                NavigationLink(NSLocalizedString("Algorithm Experiments", comment: "The title of the Algorithm Experiments section in settings")) {
                    ExperimentsSettingsView(automaticDosingStrategy: automaticDosingStrategy)
                }
            }
        }
    }

    private func pct(_ x: Double) -> String {
        x < 0.1 && x > 0 ? String(format: "%.1f%%", x * 100) : "\(Int((x * 100).rounded()))%"
    }
}

extension DosingStrengthSettings {
    static func switchToCustom() {
        var s = current
        guard s.managed else { return }
        // Keep what the level was doing as the starting point for hand edits.
        OrefDosingSettings.stored = OrefDosingSettings.current
        s.managed = false
        current = s
    }

    /// Short line for the Settings list.
    static var settingsSummary: String {
        let s = current
        let algorithm = OrefDosingSettings.stored.mode == .active ? "OpenAPS" : "Loop"
        guard s.managed else { return "\(algorithm) · Custom" }
        return "\(algorithm) · \(DosingStrength.title(s.level))\(s.autoTune ? " · Auto-tune" : "")"
    }
}
