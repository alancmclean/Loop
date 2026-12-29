//
//  ClaudeChatView.swift
//  Loop
//
//  Opened from the Claude button on the home screen: a conversation with Claude about dosing
//  (with memory and actions you confirm), and the log of its automatic decisions.
//

import SwiftUI

@MainActor
final class ClaudeChatModel: ObservableObject {
    @Published private(set) var log = AOChatLog()
    @Published private(set) var isSending = false
    @Published var error: String?
    @Published private(set) var memory: [AOMemoryNote] = []
    @Published private(set) var plans: [AOAssistantPlan] = []
    @Published private(set) var decisions: [AOClaudeDecision] = []
    @Published private(set) var status = AOStatus()

    private let manager: AdaptiveOverrideManager
    private var loaded = false

    init(manager: AdaptiveOverrideManager) {
        self.manager = manager
    }

    var hasKey: Bool { AOClaudeKeychain.hasKey }

    /// Read when the screen appears, never at app launch.
    func load() {
        if !loaded {
            log = AOChatLog.load()
            loaded = true
        }
        refresh()
    }

    func refresh() {
        memory = manager.assistantMemory()
        plans = manager.assistantPlans()
        decisions = manager.assistantDecisions().reversed()
        status = manager.status
    }

    func send(_ text: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isSending else { return }
        guard let key = AOClaudeKeychain.apiKey, !key.isEmpty else {
            error = "Add your Anthropic API key in Settings → Adaptive Adjustments → Claude."
            return
        }
        error = nil
        log.messages.append(.userText(clean, at: Date()))
        log.save()
        isSending = true
        let snapshot = log
        let model = manager.config.claudeModel
        Task {
            let turn = await AOAssistantEngine.run(log: snapshot, host: manager, model: model,
                                                   send: { body in
                let reply = try await AOAssistantEngine.urlSessionSend(key: key)(body)
                AOTokenBook.record(reply, model: model, purpose: .chat)
                return reply
            })
            log.messages += turn.messages
            log.actions += turn.actions
            log.save()
            error = turn.error.map { "Claude couldn't answer: \($0)" }
            isSending = false
            refresh()
        }
    }

    func confirm(_ id: String) {
        guard let i = log.actions.firstIndex(where: { $0.id == id }), log.actions[i].status == .pending else { return }
        let action = log.actions[i]
        log.actions[i].status = .done
        Task {
            let result = await manager.assistantPerform(action.action)
            guard let j = log.actions.firstIndex(where: { $0.id == id }) else { return }
            switch result {
            case .success(let text):
                log.actions[j].status = .done
                log.actions[j].result = text
                log.messages.append(.appNote("Confirmed: \(action.summary)", forClaude: "He confirmed: \(action.summary). Result: \(text)", at: Date()))
            case .failure(let failure):
                log.actions[j].status = .failed
                log.actions[j].result = failure.message
                log.messages.append(.appNote("Couldn't do it: \(failure.message)", forClaude: "He confirmed \(action.summary), but it failed: \(failure.message)", at: Date()))
            }
            log.save()
            refresh()
        }
    }

    func decline(_ id: String) {
        guard let i = log.actions.firstIndex(where: { $0.id == id }), log.actions[i].status == .pending else { return }
        log.actions[i].status = .declined
        log.messages.append(.appNote("Not now: \(log.actions[i].summary)", forClaude: "He declined: \(log.actions[i].summary).", at: Date()))
        log.save()
    }

    func clearConversation() {
        log = AOChatLog()
        log.save()
        error = nil
    }

    func forget(_ note: AOMemoryNote) {
        _ = manager.assistantForget(note.id)
        refresh()
    }

    func cancelPlan(_ plan: AOAssistantPlan) {
        manager.cancelPlan(id: plan.id)
        refresh()
    }

    // MARK: What the conversation shows

    enum Row: Identifiable, Equatable {
        case user(id: String, text: String)
        case claude(id: String, text: String)
        case chip(id: String, text: String)
        case action(AOChatAction)
        case note(id: String, text: String)

        var id: String {
            switch self {
            case .user(let id, _), .claude(let id, _), .chip(let id, _), .note(let id, _): return id
            case .action(let a): return "action-" + a.id
            }
        }
    }

    var rows: [Row] { Self.rows(log) }

    static func rows(_ log: AOChatLog) -> [Row] {
        var rows: [Row] = []
        for m in log.messages {
            if let note = m.note {
                rows.append(.note(id: m.id.uuidString, text: note))
                continue
            }
            for (i, block) in m.content.enumerated() {
                let id = "\(m.id.uuidString)-\(i)"
                switch block["type"]?.stringValue {
                case "text":
                    let text = (block["text"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    rows.append(m.role == .user ? .user(id: id, text: text) : .claude(id: id, text: text))
                case "tool_use":
                    let name = block["name"]?.stringValue ?? ""
                    if let toolID = block["id"]?.stringValue, let action = log.action(toolID) {
                        rows.append(.action(action))
                    } else if !AOAssistantAction.toolNames.contains(name) {
                        rows.append(.chip(id: id, text: AOAssistantPrompt.chipLabel(tool: name, input: block["input"])))
                    }
                default:
                    continue
                }
            }
        }
        return rows
    }
}

struct ClaudeChatView: View {
    @ObservedObject var model: ClaudeChatModel
    var onClose: () -> Void

    enum Tab: Hashable { case suggestions, chat, decisions }
    @State private var tab: Tab
    @State private var draft = ""
    @State private var showingMemory = false
    @State private var confirmingClear = false
    @FocusState private var composerFocused: Bool

    init(model: ClaudeChatModel, tab: Tab = .chat, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _tab = State(initialValue: tab)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("", selection: $tab) {
                    Text("Suggestions").tag(Tab.suggestions)
                    Text("Chat").tag(Tab.chat)
                    Text("Decisions").tag(Tab.decisions)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, HomeLayout.edge)
                .padding(.vertical, 8)

                switch tab {
                case .suggestions: ClaudeSuggestionsView()
                case .chat: chat
                case .decisions: ClaudeDecisionsList(model: model)
                }
            }
            .background(HomeTheme.ground.ignoresSafeArea())
            .navigationTitle("Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose)
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showingMemory = true } label: { Label("Memory", systemImage: "brain") }
                        Button(role: .destructive) { confirmingClear = true } label: { Label("Clear conversation", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("More")
                }
            }
            .confirmationDialog("Clear the conversation?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear conversation", role: .destructive) { model.clearConversation() }
            } message: {
                Text("Memory and plans stay.")
            }
            .sheet(isPresented: $showingMemory) {
                ClaudeMemoryView(model: model)
            }
        }
        .onAppear { model.load() }
        .onReceive(NotificationCenter.default.publisher(for: .adaptiveOverrideStatusDidChange)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .openClaudeSuggestions)) { _ in tab = .suggestions }
    }

    // MARK: Chat

    private var chat: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.log.messages.isEmpty {
                            emptyState
                        }
                        ForEach(model.rows) { row in
                            rowView(row).id(row.id)
                        }
                        if model.isSending {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Claude is thinking…").homeStyle(.label).foregroundColor(HomeTheme.muted)
                            }
                            .padding(.vertical, 6)
                            .id("thinking")
                        }
                        if let error = model.error {
                            Text(error)
                                .homeStyle(.body)
                                .foregroundColor(HomeTheme.redText)
                                .padding(.vertical, 4)
                                .id("error")
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, HomeLayout.edge)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.rows.count) { _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: model.isSending) { _ in
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            composer
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "sparkles")
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(HomeTheme.blue)
            Text("Ask about your dosing")
                .font(HomeType.font(.value))
                .foregroundColor(HomeTheme.ink)
            Text("Claude can see your glucose, insulin and its own decisions, remember what you tell it, and set up plans you confirm. It never chooses a dose.")
                .homeStyle(.body)
                .foregroundColor(HomeTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if !model.hasKey {
                Text("Add your Anthropic API key in Settings → Adaptive Adjustments → Claude to start.")
                    .homeStyle(.body)
                    .foregroundColor(HomeTheme.redText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Self.suggestions, id: \.self) { text in
                    Button { model.send(text) } label: {
                        Text(text)
                            .homeStyle(.body)
                            .foregroundColor(HomeTheme.ink)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Capsule().fill(HomeTheme.chipNeutral))
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.hasKey || model.isSending)
                }
            }
            .padding(.top, 4)
        }
        .padding(.top, 24)
        .padding(.bottom, 8)
    }

    static let suggestions = [
        "Why is the adjustment what it is right now?",
        "I'm riding to the office tomorrow at 8. Plan for it.",
        "How have my nights been this week?",
    ]

    @ViewBuilder
    private func rowView(_ row: ClaudeChatModel.Row) -> some View {
        switch row {
        case .user(_, let text):
            HStack {
                Spacer(minLength: 48)
                Text(text)
                    .homeStyle(.body)
                    .foregroundColor(HomeTheme.ground)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.ink))
                    .textSelection(.enabled)
            }
        case .claude(_, let text):
            Text(Self.markdown(text))
                .homeStyle(.body)
                .foregroundColor(HomeTheme.ink)
                .lineSpacing(3)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
                .textSelection(.enabled)
                .padding(.trailing, 32)
        case .chip(_, let text):
            Label(text, systemImage: "magnifyingglass")
                .font(HomeType.font(.label))
                .foregroundColor(HomeTheme.muted)
                .lineLimit(2)
                .padding(.leading, 4)
        case .note(_, let text):
            Text(text)
                .homeStyle(.label)
                .foregroundColor(HomeTheme.muted)
                .frame(maxWidth: .infinity, alignment: .center)
                .multilineTextAlignment(.center)
                .padding(.vertical, 2)
        case .action(let action):
            ClaudeActionCard(action: action, onConfirm: { model.confirm(action.id) }, onDecline: { model.decline(action.id) })
                .padding(.trailing, 32)
        }
    }

    /// Claude's replies may use light markdown (bold, lists); shown as formatted text.
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Ask Claude", text: $draft, axis: .vertical)
                .font(HomeType.font(.body))
                .lineLimit(1...5)
                .focused($composerFocused)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(HomeTheme.card))
            Button {
                model.send(draft)
                draft = ""
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundColor(canSend ? HomeTheme.ink : HomeTheme.muted.opacity(0.5))
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, HomeLayout.edge - 8)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(HomeTheme.ground)
    }

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !model.isSending
    }
}

/// A proposed action: nothing happens until you tap Confirm.
struct ClaudeActionCard: View {
    let action: AOChatAction
    var onConfirm: () -> Void
    var onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(tint)
                Text(title).homeStyle(.label).foregroundColor(tint)
            }
            Text(action.summary)
                .font(HomeType.font(.rowValue))
                .foregroundColor(HomeTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let result = action.result {
                Text(result).homeStyle(.body).foregroundColor(HomeTheme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if action.status == .pending {
                HStack(spacing: 8) {
                    Button(action: onConfirm) {
                        Text("Confirm")
                            .homeStyle(.button)
                            .foregroundColor(HomeTheme.ground)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(HomeTheme.ink))
                    }
                    Button(action: onDecline) {
                        Text("Not now")
                            .homeStyle(.button)
                            .foregroundColor(HomeTheme.ink)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(Capsule().fill(HomeTheme.chipNeutral))
                    }
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(HomeTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(tint.opacity(action.status == .pending ? 0.35 : 0), lineWidth: 1))
    }

    private var title: String {
        switch action.status {
        case .pending: return "Confirm to apply"
        case .done: return "Done"
        case .declined: return "Not applied"
        case .failed: return "Couldn't apply"
        }
    }

    private var icon: String {
        switch action.status {
        case .pending: return "hand.tap.fill"
        case .done: return "checkmark.circle.fill"
        case .declined: return "xmark.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch action.status {
        case .pending: return HomeTheme.blue
        case .done: return HomeTheme.greenInk
        case .declined: return HomeTheme.muted
        case .failed: return HomeTheme.redText
        }
    }
}

/// What Adaptive Adjustments is doing, plans you confirmed, and Claude's automatic decisions.
struct ClaudeDecisionsList: View {
    @ObservedObject var model: ClaudeChatModel

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.status.lastDecision).homeStyle(.body).foregroundColor(HomeTheme.ink)
                    if let claude = model.status.claude {
                        Text(claude).homeStyle(.label).foregroundColor(HomeTheme.muted)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Now")
            }

            if !model.plans.isEmpty {
                Section {
                    ForEach(model.plans) { plan in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(AOAssistantAction.plan(scale: plan.scale, start: plan.start, end: plan.end, reason: plan.reason)
                                        .summary(now: Date(), calendar: .current))
                                    .homeStyle(.body)
                                    .foregroundColor(HomeTheme.ink)
                            }
                            Spacer()
                            Button("Cancel", role: .destructive) { model.cancelPlan(plan) }
                                .buttonStyle(.borderless)
                                .font(HomeType.font(.label))
                        }
                    }
                } header: {
                    Text("Plans")
                }
            }

            Section {
                if model.decisions.isEmpty {
                    Text("No decisions yet. They appear here when “Let Claude set the percentage” is on in Settings → Adaptive Adjustments.")
                        .homeStyle(.body)
                        .foregroundColor(HomeTheme.muted)
                } else {
                    ForEach(model.decisions) { d in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(Self.time(d.date))
                                .homeStyle(.label)
                                .foregroundColor(HomeTheme.muted)
                                .monospacedDigit()
                                .frame(width: 52, alignment: .leading)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(AODecisionEngine.percent(d.scale))
                                        .font(HomeType.font(.rowValue))
                                        .foregroundColor(d.scale > 1.005 ? HomeTheme.coral : d.scale < 0.995 ? HomeTheme.blue : HomeTheme.ink)
                                        .monospacedDigit()
                                    if let g = d.glucose {
                                        Text("at \(Int(g.rounded()))").homeStyle(.label).foregroundColor(HomeTheme.muted).monospacedDigit()
                                    }
                                }
                                Text(d.reason)
                                    .homeStyle(.body)
                                    .foregroundColor(HomeTheme.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("Claude's decisions, last 48 hours")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(HomeTheme.ground)
        .onAppear { model.refresh() }
    }

    static func time(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: date)
    }
}

/// What Claude remembers: shown in full, deletable one by one.
struct ClaudeMemoryView: View {
    @ObservedObject var model: ClaudeChatModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if model.memory.isEmpty {
                        Text("Nothing yet. Tell Claude things worth keeping (“remember I ride on Tuesdays and Thursdays”) and they'll show up here.")
                            .homeStyle(.body)
                            .foregroundColor(HomeTheme.muted)
                    }
                    ForEach(model.memory) { note in
                        Text(note.text).homeStyle(.body).foregroundColor(HomeTheme.ink)
                            .swipeActions {
                                Button("Forget", role: .destructive) { model.forget(note) }
                            }
                    }
                } footer: {
                    Text("Claude uses these notes in every chat and in its automatic decisions. Swipe left to forget one.")
                }
            }
            .navigationTitle("Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear { model.refresh() }
    }
}
