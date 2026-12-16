//
//  ClaudeInstructionsView.swift
//  Loop
//
//  Read and edit the instructions Claude gets when it sets the insulin-needs percentage.
//

import SwiftUI

struct ClaudeInstructionsView: View {
    @ObservedObject var viewModel: AdaptiveOverrideViewModel

    @State private var draft = ""
    @State private var loaded = false
    @State private var confirmReset = false
    @Environment(\.dismiss) private var dismiss

    private var isEdited: Bool { viewModel.config.claudeInstructions != nil }
    private var tooLong: Bool { draft.count > AOClaude.instructionsMaxLength }
    private var isEmpty: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        List {
            Section(footer: Text("Sent to Claude with every request, before your glucose and insulin. Change it to tell Claude what you want it to do differently. Saving takes effect at the next CGM reading.")) {
                TextEditor(text: $draft)
                    .font(.system(size: 14, design: .monospaced))
                    .frame(minHeight: 340)
                    .autocorrectionDisabled()
                HStack {
                    Text("\(draft.count) of \(AOClaude.instructionsMaxLength) characters")
                        .font(.footnote)
                        .foregroundColor(tooLong ? .red : .secondary)
                    Spacer()
                    if isEdited {
                        Button("Reset to default", role: .destructive) { confirmReset = true }
                            .font(.footnote)
                    }
                }
            }

            Section(header: Text("Always added, can't be edited"),
                    footer: Text("Loop enforces these in its own code, so changing the text above can't switch them off.")) {
                Text(AOClaude.safetyRules)
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
        .insetGroupedListStyle()
        .navigationTitle("Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }.disabled(isEmpty || tooLong)
            }
        }
        .alert("Reset the instructions?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) {
                viewModel.update { $0.claudeInstructions = nil }
                draft = AOClaude.defaultInstructions
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your edits will be replaced by Loop's default instructions.")
        }
        .onAppear {
            guard !loaded else { return }
            draft = viewModel.config.claudeInstructions ?? AOClaude.defaultInstructions
            loaded = true
        }
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= AOClaude.instructionsMaxLength else { return }
        // Saving the default text unchanged keeps following the default as it improves in later updates.
        viewModel.update { $0.claudeInstructions = trimmed == AOClaude.defaultInstructions ? nil : trimmed }
        dismiss()
    }
}
