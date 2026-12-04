//
//  SnackNudgeView.swift
//  Loop
//
//  Settings for Snack Nudge, the display-only line on the home-screen glucose chart.
//

import SwiftUI

final class SnackNudgeViewModel: ObservableObject {
    @Published var settings = SnackNudgeSettings.current

    func update(_ change: (inout SnackNudgeSettings) -> Void) {
        var s = settings
        change(&s)
        SnackNudgeSettings.current = s
        settings = s
    }
}

struct SnackNudgeView: View {
    @StateObject private var viewModel = SnackNudgeViewModel()

    private func hourLabel(_ hour: Int) -> String {
        if hour == 0 || hour == 24 { return "Midnight" }
        if hour == 12 { return "Noon" }
        return hour < 12 ? "\(hour) am" : "\(hour - 12) pm"
    }

    var body: some View {
        Form {
            Section(footer: Text("Adds a second line to the home-screen glucose chart that reads higher than your real glucose, to make an unplanned snack less tempting. Your real readings stay on the chart as dots.")) {
                Toggle("Snack Nudge", isOn: Binding(get: { viewModel.settings.enabled },
                                                    set: { v in viewModel.update { $0.enabled = v } }))
            }

            if viewModel.settings.enabled {
                Section(header: Text("Strength"),
                        footer: Text("Largest extra amount, reached when you're really at 180 or above. It varies a little day to day so you can't just subtract it, and fades to nothing as you approach 120.")) {
                    Picker("Strength", selection: Binding(get: { viewModel.settings.strength },
                                                          set: { v in viewModel.update { $0.strength = v } })) {
                        Text("Gentle (up to +20)").tag(SnackNudgeSettings.Strength.gentle)
                        Text("Medium (up to +30)").tag(SnackNudgeSettings.Strength.medium)
                        Text("Strong (up to +40)").tag(SnackNudgeSettings.Strength.strong)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Section(header: Text("Active hours"),
                        footer: Text("Limit it to when unplanned snacking happens, like evenings, so it stays noticeable. Midnight to midnight means all day.")) {
                    Picker("From", selection: Binding(get: { viewModel.settings.activeFromHour },
                                                      set: { v in viewModel.update { $0.activeFromHour = v } })) {
                        ForEach(0..<24, id: \.self) { Text(hourLabel($0)).tag($0) }
                    }
                    Picker("To", selection: Binding(get: { viewModel.settings.activeToHour },
                                                    set: { v in viewModel.update { $0.activeToHour = v } })) {
                        ForEach(1...24, id: \.self) { Text(hourLabel($0)).tag($0) }
                    }
                }
            }

            Section(header: Text("Always real")) {
                Text("The line is hidden when you're under 120, falling faster than 1 per minute, when Loop predicts under 100 in the next hour, or when the reading is over 10 minutes old.")
                Text("It's never saved, never sent to Apple Health, and never used for dosing by Loop or OpenAPS. The status bar number, Watch, widgets, and the bolus and carb screens always show your real glucose.")
                Text("While the line shows, press-and-hold readouts on the glucose chart are off, so you can't read a nudge value as a number.")
            }
            .font(.footnote)
            .foregroundColor(.secondary)
        }
        .navigationTitle("Snack Nudge")
    }
}
