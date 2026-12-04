//
//  SnackNudgeView.swift
//  Loop
//
//  Settings for Snack Nudge, in the home screen's visual style.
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
        if hour == 0 || hour == 24 { return NSLocalizedString("Midnight", comment: "Snack nudge hour") }
        if hour == 12 { return NSLocalizedString("Noon", comment: "Snack nudge hour") }
        return hour < 12 ? "\(hour) am" : "\(hour - 12) pm"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                toggleCard

                if viewModel.settings.enabled {
                    sectionLabel(NSLocalizedString("Strength", comment: "Snack nudge section"))
                    HStack(spacing: 8) {
                        ForEach(SnackNudgeSettings.Strength.allCases, id: \.self) { strength in
                            strengthButton(strength)
                        }
                    }
                    Text(NSLocalizedString("Varies a little each day, and fades to nothing as you get near 120.", comment: "Snack nudge strength footnote"))
                        .font(.system(size: 12))
                        .foregroundColor(HomeTheme.muted)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)

                    sectionLabel(NSLocalizedString("Active hours", comment: "Snack nudge section"))
                    HStack(spacing: 8) {
                        hourMenu(NSLocalizedString("From", comment: "Snack nudge start hour"), hours: Array(0..<24),
                                 value: viewModel.settings.activeFromHour) { v in viewModel.update { $0.activeFromHour = v } }
                        hourMenu(NSLocalizedString("Until", comment: "Snack nudge end hour"), hours: Array(1...24),
                                 value: viewModel.settings.activeToHour) { v in viewModel.update { $0.activeToHour = v } }
                    }
                }

                alwaysRealCard
                    .padding(.top, 22)
            }
            .padding(16)
        }
        .background(HomeTheme.ground.ignoresSafeArea())
        .navigationTitle(NSLocalizedString("Snack Nudge", comment: "Snack nudge screen title"))
    }

    private var toggleCard: some View {
        HStack(spacing: 14) {
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(HomeTheme.coral)
                .frame(width: 48, height: 48)
                .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(HomeTheme.coralSoft))
            VStack(alignment: .leading, spacing: 3) {
                Text(NSLocalizedString("Nudge", comment: "Snack nudge toggle title"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(HomeTheme.ink)
                Text(NSLocalizedString("Shows a higher number and line on your home screen to make unplanned snacks less tempting", comment: "Snack nudge toggle description"))
                    .font(.system(size: 13))
                    .foregroundColor(HomeTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle("", isOn: Binding(get: { viewModel.settings.enabled },
                                     set: { v in viewModel.update { $0.enabled = v } }))
                .labelsHidden()
                .tint(HomeTheme.green)
                .accessibilityLabel(NSLocalizedString("Snack Nudge", comment: "Snack nudge toggle accessibility label"))
        }
        .padding(18)
        .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(HomeTheme.card))
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(HomeTheme.muted)
            .padding(.horizontal, 10)
            .padding(.top, 22)
            .padding(.bottom, 8)
    }

    private func strengthName(_ strength: SnackNudgeSettings.Strength) -> String {
        switch strength {
        case .gentle: return NSLocalizedString("Gentle", comment: "Snack nudge strength")
        case .medium: return NSLocalizedString("Medium", comment: "Snack nudge strength")
        case .strong: return NSLocalizedString("Strong", comment: "Snack nudge strength")
        }
    }

    private func strengthButton(_ strength: SnackNudgeSettings.Strength) -> some View {
        let selected = viewModel.settings.strength == strength
        return Button {
            viewModel.update { $0.strength = strength }
        } label: {
            VStack(spacing: 4) {
                Text("+\(Int(strength.maxOffset))")
                    .font(HomeTheme.rounded(22, .heavy))
                    .foregroundColor(HomeTheme.ink)
                Text(strengthName(strength))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(HomeTheme.muted)
            }
            .frame(maxWidth: .infinity, minHeight: 88)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(selected ? HomeTheme.coralSoft : HomeTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).stroke(selected ? HomeTheme.coral : Color.clear, lineWidth: 2))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func hourMenu(_ title: String, hours: [Int], value: Int, set: @escaping (Int) -> Void) -> some View {
        Menu {
            ForEach(hours, id: \.self) { hour in
                Button(hourLabel(hour)) { set(hour) }
            }
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundColor(HomeTheme.muted)
                Text(hourLabel(value))
                    .font(HomeTheme.rounded(18, .bold))
                    .foregroundColor(HomeTheme.ink)
            }
            .frame(maxWidth: .infinity, minHeight: 60)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(HomeTheme.card))
        }
    }

    private var alwaysRealCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(NSLocalizedString("Always real", comment: "Snack nudge safety card title"))
                .font(HomeTheme.rounded(16, .bold))
                .foregroundColor(HomeTheme.greenText)
            rule(NSLocalizedString("Off when you’re under 120, dropping, Loop sees a low coming, or the reading is over 10 minutes old", comment: "Snack nudge rule"))
            rule(NSLocalizedString("Touch and hold the big number to see your real glucose", comment: "Snack nudge rule"))
            rule(NSLocalizedString("Never saved, never sent to Apple Health, never used for dosing by Loop or OpenAPS", comment: "Snack nudge rule"))
            rule(NSLocalizedString("The sensor status, Watch, widgets, and the carb, bolus and prediction screens always show your real glucose", comment: "Snack nudge rule"))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(HomeTheme.greenSoft))
    }

    private func rule(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(HomeTheme.greenText)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(HomeTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
