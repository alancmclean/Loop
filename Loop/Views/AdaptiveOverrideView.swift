//
//  AdaptiveOverrideView.swift
//  Loop
//
//  Settings, status, quick logs, learned patterns, suggestions and weekly report
//  for the adaptive override layer.
//

import SwiftUI

final class AdaptiveOverrideViewModel: ObservableObject {
    private let manager: AdaptiveOverrideManager

    @Published var config: AOConfig
    @Published var status: AOStatus
    @Published var factors: AOLearnedFactors
    @Published var habits: [AOMealHabit]
    @Published var suggestions: AOSettingsSuggestions
    @Published var report: AOReport?
    @Published var notes: [String]
    @Published var knownLocations: [String]
    @Published var isRelearning = false
    @Published var profile: AOTimeOfDayProfile
    @Published var workoutPrepUntil: Date?
    @Published var hasClaudeKey = AOClaudeKeychain.hasKey
    @Published var claudeTestResult: String?
    @Published var isTestingClaude = false

    private var observer: NSObjectProtocol?

    init(manager: AdaptiveOverrideManager) {
        self.manager = manager
        config = manager.config
        status = manager.status
        factors = manager.learnedFactors
        habits = manager.mealHabits
        suggestions = manager.suggestions
        report = manager.reports.first
        notes = manager.effectivenessNotes
        knownLocations = manager.knownSiteLocations
        profile = manager.timeOfDayProfile
        workoutPrepUntil = manager.workoutPrepUntil
        observer = NotificationCenter.default.addObserver(forName: .adaptiveOverrideStatusDidChange, object: manager, queue: .main) { [weak self] _ in
            self?.reload()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func reload() {
        config = manager.config
        status = manager.status
        factors = manager.learnedFactors
        habits = manager.mealHabits
        suggestions = manager.suggestions
        report = manager.reports.first
        notes = manager.effectivenessNotes
        knownLocations = manager.knownSiteLocations
        profile = manager.timeOfDayProfile
        workoutPrepUntil = manager.workoutPrepUntil
    }

    func startWorkoutPrep() { manager.startWorkoutPrep(); workoutPrepUntil = manager.workoutPrepUntil }
    func cancelWorkoutPrep() { manager.cancelWorkoutPrep(); workoutPrepUntil = nil }

    func update(_ change: (inout AOConfig) -> Void) {
        var c = config
        change(&c)
        manager.config = c
        config = manager.config
    }

    func setSignal(_ signal: AOSignal, enabled: Bool) {
        manager.setSignal(signal, enabled: enabled)
        config = manager.config
    }

    func log(_ kind: AOLogKind) { manager.addLog(kind) }

    func saveClaudeKey(_ key: String) {
        AOClaudeKeychain.apiKey = key
        hasClaudeKey = AOClaudeKeychain.hasKey
    }

    func removeClaudeKey() {
        AOClaudeKeychain.apiKey = nil
        hasClaudeKey = false
        update { $0.useClaude = false }
    }

    func testClaude() {
        isTestingClaude = true
        claudeTestResult = nil
        Task {
            let result = await manager.testClaude()
            await MainActor.run { self.claudeTestResult = result; self.isTestingClaude = false; self.reload() }
        }
    }

    func logSite(location: String?) {
        manager.logSiteChange(location: location)
        knownLocations = manager.knownSiteLocations
    }

    var reportManager: AdaptiveOverrideManager { manager }

    func relearnNow() {
        isRelearning = true
        Task {
            try? await manager.relearn(forceWeekly: true)
            await manager.update()
            await MainActor.run { self.isRelearning = false; self.reload() }
        }
    }
}

struct AdaptiveOverrideView: View {
    @StateObject private var viewModel: AdaptiveOverrideViewModel

    init(manager: AdaptiveOverrideManager) {
        _viewModel = StateObject(wrappedValue: AdaptiveOverrideViewModel(manager: manager))
    }
    @State private var newLocation = ""
    @State private var confirmAutomatic = false
    @State private var confirmClaude = false
    @State private var claudeKeyDraft = ""

    private let commonLocations = ["Abdomen left", "Abdomen right", "Arm left", "Arm right", "Thigh left", "Thigh right", "Back left", "Back right"]

    var body: some View {
        List {
            statusSection
            claudeSection
            workoutSection
            controlSection
            quickLogSection
            siteSection
            patternsSection
            profileSection
            habitsSection
            suggestionsSection
            reportSection
            safetySection
        }
        .insetGroupedListStyle()
        .navigationTitle("Adaptive Adjustments")
        .onAppear { viewModel.reload() }
        .alert(isPresented: $confirmAutomatic) {
            Alert(title: Text("Turn on automatic mode?"),
                  message: Text("Loop will change your basal, ISF and carb ratio by up to \(pct(viewModel.config.effectiveRange.lowerBound))–\(pct(viewModel.config.effectiveRange.upperBound)) without asking. Use suggest mode for a week or two first to check its calls."),
                  primaryButton: .destructive(Text("Turn on")) { viewModel.update { $0.mode = .automatic } },
                  secondaryButton: .cancel())
        }
    }

    // MARK: Sections

    private var statusSection: some View {
        Section(header: Text("Now")) {
            if OrefDosingSettings.isActive {
                Label("OpenAPS is dosing: only activity adjustments (ride prediction, live ride detection, movement, bolus damping) run here. Alerts, reminders, learning and reports continue.", systemImage: "figure.outdoor.cycle")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if !viewModel.config.enabled {
                Text("Off. Loop is using your normal settings.").foregroundColor(.secondary)
            } else {
                HStack {
                    Text("Adjustment")
                    Spacer()
                    Text(viewModel.status.appliedScale.map(pct) ?? "100%").bold()
                }
                Text(viewModel.status.lastDecision).font(.footnote).foregroundColor(.secondary)
                if viewModel.status.siteFailureSuspected {
                    Label("Possible site problem — check your site", systemImage: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                }
                if let forecast = viewModel.status.dayForecast {
                    Label(forecast, systemImage: "calendar").font(.footnote)
                }
                if !viewModel.status.activeSignals.isEmpty {
                    Text("Active: " + viewModel.status.activeSignals.map(\.displayName).joined(separator: ", "))
                        .font(.footnote)
                }
                HStack {
                    Text("Recent sensitivity")
                    Spacer()
                    Text(viewModel.status.autosensHours >= 4 ? pct(viewModel.status.autosens) : "Not enough fasting data")
                        .foregroundColor(.secondary)
                }
            }
        }
    }

    private var claudeSection: some View {
        Section(header: Text("Claude"), footer: Text("Your phone checks every CGM reading and asks Claude only when there's something to decide: going high or low, moving fast, away from Loop's forecast, a new bolus or activity. In range and steady, and through quiet nights, it isn't asked. Claude gets your last hours of glucose, insulin on board, boluses, logged carbs, steps, sleep and site age, and sets the insulin-needs percentage instead of the learned patterns, and how long it should stand. It stays within your lowest/highest limits, can't raise insulin while you're low or falling or a site problem is suspected, raises at most 5% at a time, and never chooses a dose: Loop still does. Reductions that protect against lows still apply on top: before and after rides, moving around, and high insulin on board. If Claude can't be reached or answers something unusable, Loop eases back to your normal settings. Uses your Anthropic API key (stored only in this phone's Keychain); each call is billed to it and sends that data to Anthropic.")) {
            Toggle("Let Claude set the percentage", isOn: Binding(get: { viewModel.config.useClaude }, set: { on in
                if on { confirmClaude = true } else { viewModel.update { $0.useClaude = false } }
            }))
            .disabled(!viewModel.hasClaudeKey)
            .alert(isPresented: $confirmClaude) {
                Alert(title: Text("Let Claude set insulin needs?"),
                      message: Text("Claude will choose between \(pct(AOClaude.range(viewModel.config).lowerBound)) and \(pct(AOClaude.range(viewModel.config).upperBound)) when something needs a decision, behind all the usual safety checks. This is experimental: watch it closely for the first days.\(viewModel.config.mode == .suggest ? " Adaptive Adjustments is in Suggest mode, so you'll get notifications rather than automatic changes." : "")"),
                      primaryButton: .destructive(Text("Turn on")) { viewModel.update { $0.useClaude = true } },
                      secondaryButton: .cancel())
            }
            Picker("Model", selection: Binding(get: { viewModel.config.claudeModel }, set: { v in viewModel.update { $0.claudeModel = v } })) {
                ForEach(AOClaude.models, id: \.id) { model in Text(model.name).tag(model.id) }
            }
            if viewModel.hasClaudeKey {
                HStack {
                    Label("API key saved", systemImage: "key.fill")
                    Spacer()
                    Button("Remove", role: .destructive) { viewModel.removeClaudeKey() }
                }
                Button(viewModel.isTestingClaude ? "Asking Claude…" : "Ask Claude now") { viewModel.testClaude() }
                    .disabled(viewModel.isTestingClaude || !viewModel.config.enabled || !viewModel.config.useClaude)
            } else {
                SecureField("Anthropic API key (sk-ant-…)", text: $claudeKeyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Save key") { viewModel.saveClaudeKey(claudeKeyDraft); claudeKeyDraft = "" }
                    .disabled(claudeKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            NavigationLink(destination: ClaudeInstructionsView(viewModel: viewModel)) {
                HStack {
                    Text("Instructions")
                    Spacer()
                    Text(viewModel.config.claudeInstructions == nil ? "Default" : "Edited").foregroundColor(.secondary)
                }
            }
            if viewModel.config.useClaude, let line = viewModel.claudeTestResult ?? viewModel.status.claude {
                Text(line).font(.footnote).foregroundColor(.secondary)
            }
        }
    }

    private var controlSection: some View {
        Section(header: Text("Settings"), footer: Text("Suggest mode only sends notifications. Automatic mode applies a Loop override, which you can cancel any time from the main screen.")) {
            Toggle("Enabled", isOn: Binding(get: { viewModel.config.enabled }, set: { v in viewModel.update { $0.enabled = v } }))
            Picker("Mode", selection: Binding(get: { viewModel.config.mode }, set: { mode in
                if mode == .automatic { confirmAutomatic = true } else { viewModel.update { $0.mode = .suggest } }
            })) {
                Text("Suggest").tag(AOConfig.Mode.suggest)
                Text("Automatic").tag(AOConfig.Mode.automatic)
            }
            .pickerStyle(.segmented)
            Stepper("Lowest: \(pct(viewModel.config.effectiveRange.lowerBound))",
                    value: Binding(get: { viewModel.config.minScale }, set: { v in viewModel.update { $0.minScale = v } }),
                    in: AOConfig.absoluteMinScale...1.0, step: 0.05)
            Stepper("Highest: \(pct(viewModel.config.effectiveRange.upperBound))",
                    value: Binding(get: { viewModel.config.maxScale }, set: { v in viewModel.update { $0.maxScale = v } }),
                    in: 1.0...AOConfig.absoluteMaxScale, step: 0.05)
            Picker("Learning strength", selection: Binding(get: { viewModel.config.learningStrength }, set: { v in viewModel.update { $0.learningStrength = v } })) {
                Text("Standard").tag(AOConfig.LearningStrength.standard)
                Text("Strong").tag(AOConfig.LearningStrength.strong)
            }
            if viewModel.config.learningStrength == .strong {
                Text("Strong: the time-of-day profile learns twice as fast, reaches 60–125% and responds to highs sooner; learned patterns need fewer examples; the highest total adjustment is at least 130%. Increases are still blocked when you're low or falling, or a site problem is suspected.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            Toggle("Time-of-day profile in OpenAPS mode", isOn: Binding(get: { viewModel.config.learnedPatternsInOpenAPS }, set: { v in viewModel.update { $0.learnedPatternsInOpenAPS = v } }))
            Toggle("Detect rides and runs live (motion sensors)", isOn: Binding(get: { viewModel.config.useMotionDetection }, set: { v in viewModel.update { $0.useMotionDetection = v } }))
            Toggle("Prepare for the ride home (learned)", isOn: Binding(get: { viewModel.config.predictRideHome }, set: { v in viewModel.update { $0.predictRideHome = v } }))
            Toggle("Quiet-day adjustment (learned)", isOn: Binding(get: { viewModel.config.quietDayAdjustment }, set: { v in viewModel.update { $0.quietDayAdjustment = v } }))
            Toggle("Smaller automatic boluses around rides", isOn: Binding(get: { viewModel.config.dampAutomaticBolusesAroundActivity }, set: { v in viewModel.update { $0.dampAutomaticBolusesAroundActivity = v } }))
            Toggle("Raise target before rides", isOn: Binding(get: { viewModel.config.prepRaisesTarget }, set: { v in viewModel.update { $0.prepRaisesTarget = v } }))
            Toggle("Higher target after exercise", isOn: Binding(get: { viewModel.config.postExerciseTarget }, set: { v in viewModel.update { $0.postExerciseTarget = v } }))
            Toggle("Time-of-day profile", isOn: Binding(get: { viewModel.config.useTimeOfDayProfile }, set: { v in viewModel.update { $0.useTimeOfDayProfile = v } }))
            Toggle("Auto-prepare at usual workout times", isOn: Binding(get: { viewModel.config.autoWorkoutPrep }, set: { v in viewModel.update { $0.autoWorkoutPrep = v } }))
            Toggle("High insulin-on-board guard", isOn: Binding(get: { viewModel.config.stackingGuard }, set: { v in viewModel.update { $0.stackingGuard = v } }))
            Toggle("Recent-sensitivity adjustment", isOn: Binding(get: { viewModel.config.useAutosens }, set: { v in viewModel.update { $0.useAutosens = v } }))
            Toggle("Site problem alerts", isOn: Binding(get: { viewModel.config.siteFailureAlerts }, set: { v in viewModel.update { $0.siteFailureAlerts = v } }))
            Toggle("Pre-bolus reminders", isOn: Binding(get: { viewModel.config.preBolusReminders }, set: { v in viewModel.update { $0.preBolusReminders = v } }))
        }
    }

    private var workoutSection: some View {
        Section(header: Text("Workout"), footer: Text("Automatic: before a likely ride (learned from your mornings), and when a ride or run is detected by your iPhone's motion sensors, insulin is reduced by 25% (meal boluses too) with no change to your target. Automatic boluses pause during the ride and are half-size for 3 hours after, so Loop or OpenAPS don't over-correct the post-ride rise. The button below is optional, for rides it can't predict.")) {
            if let until = viewModel.workoutPrepUntil, until > Date() {
                HStack {
                    Text("Workout prep on until \(until, style: .time)")
                    Spacer()
                    Button("Cancel") { viewModel.cancelWorkoutPrep() }
                }
            } else {
                Button("Workout soon") { viewModel.startWorkoutPrep() }
            }
        }
    }

    private var profileSection: some View {
        Section(header: Text("Time-of-day profile"), footer: Text("Learned from where your lows and highs happen over the last 7 days (glucose only). Hours with lows get less insulin 1–2 hours before.")) {
            let hours: [Int] = viewModel.profile.factors.keys.filter { abs((viewModel.profile.factors[$0] ?? 1) - 1.0) >= 0.005 }.sorted()
            if hours.isEmpty {
                Text("No changes yet.").foregroundColor(.secondary)
            }
            ForEach(hours, id: \.self) { hour in
                row(String(format: "%02d:00–%02d:00", hour, (hour + 1) % 24), pct(viewModel.profile.factors[hour] ?? 1))
            }
        }
    }

    private var quickLogSection: some View {
        Section(header: Text("Quick log"), footer: Text("Things Apple Health can't see. Each is learned like the other signals once it has happened a few times.")) {
            HStack {
                ForEach(AOLogKind.allCases, id: \.self) { kind in
                    Button(kind.displayName) { viewModel.log(kind) }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private var siteSection: some View {
        Section(header: Text("Log site change"), footer: Text("Pod and site changes from your pump are picked up automatically. Logging the location lets Loop learn whether some sites work better for you.")) {
            let locations = viewModel.knownLocations + commonLocations.filter { c in !viewModel.knownLocations.contains { $0.lowercased() == c.lowercased() } }
            ForEach(locations.prefix(8), id: \.self) { location in
                Button(location) { viewModel.logSite(location: location) }
            }
            HStack {
                TextField("Other location", text: $newLocation)
                Button("Log") {
                    viewModel.logSite(location: newLocation.isEmpty ? nil : newLocation)
                    newLocation = ""
                }
            }
        }
    }

    private var patternsSection: some View {
        Section(header: Text("Your patterns"), footer: Text("Insulin needed while each signal was active, compared with normal hours at the same time of day. Hours near meals and boluses are left out, so carb counts don't affect these, and so are hours when another signal was active too. A signal needs at least 3 usable episodes before it does anything.\n\nStuck high is judged differently: by what happened next. Still high 3 hours later with no low means a little more insulin; a low within 5 hours means a little less.")) {
            if viewModel.factors.signals.isEmpty {
                Text("Learning… needs a few days of data.").foregroundColor(.secondary)
            }
            ForEach(viewModel.factors.signals, id: \.self) { signal in
                Toggle(isOn: Binding(get: { !viewModel.config.disabledSignals.contains(signal) },
                                     set: { viewModel.setSignal(signal, enabled: $0) })) {
                    VStack(alignment: .leading) {
                        Text(signal.displayName)
                        Text(viewModel.factors.episodeSummary(for: signal))
                            .font(.footnote).foregroundColor(.secondary)
                        if let skipped = viewModel.factors.skipSummary(for: signal) {
                            Text(skipped).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Button(viewModel.isRelearning ? "Learning…" : "Re-learn now") { viewModel.relearnNow() }
                .disabled(viewModel.isRelearning)
        }
    }

    private var habitsSection: some View {
        Section(header: Text("Usual meal times"), footer: Text("Found from glucose rises and meal boluses, not logged carbs. Reminders come about 20 minutes before.")) {
            if viewModel.habits.isEmpty {
                Text("No regular meal times found yet.").foregroundColor(.secondary)
            }
            ForEach(viewModel.habits, id: \.self) { habit in
                HStack {
                    Text("\(habit.weekend ? "Weekends" : "Weekdays") \(habit.timeString)")
                    Spacer()
                    Text("\(Int((habit.frequency * 100).rounded()))% of days").foregroundColor(.secondary)
                }
            }
        }
    }

    private var suggestionsSection: some View {
        Section(header: Text("Settings suggestions"), footer: Text("From fasting hours and clean corrections over the last 4 weeks. Never applied automatically: review them, ideally with your care team, and change them in Therapy Settings if you agree. Carb ratio isn't suggested because logged carbs aren't reliable enough.")) {
            if viewModel.suggestions.isEmpty {
                Text("No changes suggested.").foregroundColor(.secondary)
            }
            ForEach(viewModel.suggestions.basal) { s in
                HStack {
                    Text(String(format: "Basal %02d:00", s.hour))
                    Spacer()
                    Text(String(format: "%.3f → %.3f U/h", s.current, s.suggested))
                        .foregroundColor(s.suggested > s.current ? .orange : .blue)
                }
            }
            if let isf = viewModel.suggestions.isf {
                HStack {
                    Text("ISF")
                    Spacer()
                    Text("\(Int(isf.current)) → \(Int(isf.suggested)) mg/dL/U (\(isf.episodes) corrections)")
                }
            }
        }
    }

    private var reportSection: some View {
        Section(header: Text("Weekly report")) {
            NavigationLink(destination: WeeklyReportsView(manager: viewModel.reportManager)) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Weekly reports")
                    if let r = viewModel.report {
                        Text("\(r.dateRangeText): \(r.headline)").font(.footnote).foregroundColor(.secondary)
                    } else {
                        Text("Look back at your week, with suggestions").font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            ForEach(viewModel.notes.suffix(5), id: \.self) { Text($0).font(.footnote).foregroundColor(.secondary) }
        }
    }

    private var safetySection: some View {
        Section(header: Text("Safety limits")) {
            Text("""
            • Default range 80–120%; you can widen it to \(pct(AOConfig.absoluteMinScale))–\(pct(AOConfig.absoluteMaxScale)), and at or below \(pct(AOClaude.pauseThreshold)) automatic boluses stop too
            • Increases at most 5% every 5 minutes; cuts below 100% apply at once
            • Below 50% for at most 90 minutes in 4 hours, and not at 180 mg/dL or higher unless falling fast
            • With Claude, above 120% only at 140 mg/dL or higher without much extra insulin on board
            • The percentage also scales the bolus calculator. If you eat while it's very low, cancel it on the main screen first
            • No increases below 90 mg/dL, when falling fast, or when a site problem is suspected
            • Never replaces an override you or a caregiver set
            • Stops when CGM data is stale; each override expires after an hour unless renewed
            • Turns off any signal linked to more lows, and drops to suggest mode if your lows rise overall
            • Your max bolus and max basal limits still apply
            """).font(.footnote)
        }
    }

    // MARK: Helpers

    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label); Spacer(); Text(value).foregroundColor(.secondary) }
    }

    private func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))%" }
    private func pct1(_ x: Double) -> String { String(format: "%.1f%%", x * 100) }
}
