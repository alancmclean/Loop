//
//  AOAssistant.swift
//  Loop
//
//  "Ask Claude": a conversation with Claude about dosing, opened from the home screen.
//
//  What it can do:
//   - Look things up on its own (tools that only read): your numbers right now, past days,
//     its own recent automatic decisions, and its memory.
//   - Remember things you tell it (short notes, shown and deletable in the app). The notes
//     also go to the 5-minute Claude decisions as context.
//   - Propose actions, which happen only when you tap Confirm on a card in the conversation:
//     a planned insulin-needs percentage for a time window (now or up to 48 h ahead), clearing
//     plans, "Workout soon", and quick logs (alcohol, sick, stressed, site change).
//
//  What it can't do: choose or deliver a dose, change temp basals, or change any setting or
//  limit. A plan is an insulin-needs percentage like Claude mode's, clamped to your limits and
//  run through every guard of the decision engine (no increase while low or falling or with a
//  suspected site problem, 5% steps up, the 120% cap rules, never over your own overrides).
//

import Foundation

// MARK: - JSON for the Messages API, storable

indirect enum AOJSON: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: AOJSON])
    case array([AOJSON])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([AOJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: AOJSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }

    /// From JSONSerialization output.
    init(any value: Any) {
        switch value {
        case let s as String: self = .string(s)
        case let n as NSNumber:
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let a as [Any]: self = .array(a.map { AOJSON(any: $0) })
        case let o as [String: Any]: self = .object(o.mapValues { AOJSON(any: $0) })
        default: self = .null
        }
    }

    /// For JSONSerialization.
    var any: Any {
        switch self {
        case .string(let s): return s
        case .number(let n): return n
        case .bool(let b): return b
        case .object(let o): return o.mapValues { $0.any }
        case .array(let a): return a.map { $0.any }
        case .null: return NSNull()
        }
    }

    subscript(key: String) -> AOJSON? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var numberValue: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }
}

struct AOAssistantError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Memory

struct AOMemoryNote: Codable, Equatable, Identifiable {
    let id: String
    var text: String
    let date: Date

    static let maxLength = 300
    static let maxCount = 40

    /// Adds a note (trimmed, one line). Refuses empty, too long, duplicate, or past the limit.
    static func adding(_ text: String, to notes: [AOMemoryNote], now: Date) -> Result<[AOMemoryNote], AOAssistantError> {
        let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .failure(AOAssistantError("The note is empty.")) }
        guard clean.count <= maxLength else { return .failure(AOAssistantError("Keep notes under \(maxLength) characters.")) }
        guard !notes.contains(where: { $0.text.caseInsensitiveCompare(clean) == .orderedSame }) else {
            return .failure(AOAssistantError("Already remembered."))
        }
        guard notes.count < maxCount else {
            return .failure(AOAssistantError("Memory is full (\(maxCount) notes). Forget an old note first."))
        }
        let id = "m" + String(UUID().uuidString.prefix(6)).lowercased()
        return .success(notes + [AOMemoryNote(id: id, text: clean, date: now)])
    }
}

// MARK: - Plans (a percentage for a time window, confirmed by you)

struct AOAssistantPlan: Codable, Equatable, Identifiable {
    let id: String
    let scale: Double
    let start: Date
    let end: Date
    let reason: String

    static let minDuration: TimeInterval = 15 * 60
    static let maxDuration: TimeInterval = 6 * 3600
    static let maxLead: TimeInterval = 48 * 3600
    static let maxCount = 6

    static func active(_ plans: [AOAssistantPlan], at date: Date) -> AOAssistantPlan? {
        plans.first { $0.start <= date && date < $0.end }
    }

    /// Ended plans are dropped; a new plan replaces any plan it overlaps.
    static func adding(_ plan: AOAssistantPlan, to plans: [AOAssistantPlan], now: Date) -> [AOAssistantPlan] {
        var kept = plans.filter { $0.end > now && ($0.end <= plan.start || $0.start >= plan.end) }
        kept.append(plan)
        return Array(kept.sorted { $0.start < $1.start }.prefix(maxCount))
    }
}

// MARK: - Log of the automatic decisions

struct AOClaudeDecision: Codable, Equatable, Identifiable {
    let date: Date
    let scale: Double
    let reason: String
    let glucose: Double?
    let model: String
    var id: Date { date }

    static let keep: TimeInterval = 48 * 3600

    static func appending(_ d: AOClaudeDecision, to list: [AOClaudeDecision], now: Date) -> [AOClaudeDecision] {
        Array((list.filter { $0.date > now.addingTimeInterval(-keep) } + [d]).suffix(600))
    }
}

// MARK: - Stored data (small; UserDefaults)

enum AOAssistantStore {
    private static var defaults: UserDefaults { .appGroup ?? .standard }
    private static func key(_ name: String) -> String { "com.loopkit.Loop.Assistant." + name }

    private static func load<T: Decodable>(_ name: String, as: T.Type) -> T? {
        defaults.data(forKey: key(name)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func save<T: Encodable>(_ value: T, _ name: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key(name))
    }

    static var memory: [AOMemoryNote] {
        get { load("memory", as: [AOMemoryNote].self) ?? [] }
        set { save(newValue, "memory") }
    }

    static var plans: [AOAssistantPlan] {
        get { load("plans", as: [AOAssistantPlan].self) ?? [] }
        set { save(newValue, "plans") }
    }

    static var decisions: [AOClaudeDecision] {
        get { load("decisions", as: [AOClaudeDecision].self) ?? [] }
        set { save(newValue, "decisions") }
    }

    static func recordDecision(_ d: AOClaudeDecision) {
        decisions = AOClaudeDecision.appending(d, to: decisions, now: d.date)
    }
}

// MARK: - Actions (only on your tap)

enum AOAssistantAction: Codable, Equatable {
    case plan(scale: Double, start: Date, end: Date, reason: String)
    case clearPlans
    case workoutSoon
    case cancelWorkoutSoon
    case log(AOLogKind)
    case siteChange(location: String?)

    static let toolNames: Set<String> = ["plan_adjustment", "clear_plans", "start_workout_soon", "cancel_workout_soon", "log_event", "log_site_change"]

    /// What the confirmation card says.
    func summary(now: Date, calendar: Calendar) -> String {
        switch self {
        case .plan(let scale, let start, let end, let reason):
            let pct = "\(Int((scale * 100).rounded()))%"
            let window = start <= now.addingTimeInterval(60)
                ? "now until \(Self.time(end, now: now, calendar: calendar))"
                : "\(Self.time(start, now: now, calendar: calendar)) to \(Self.time(end, now: now, calendar: calendar))"
            return "Insulin needs \(pct), \(window)" + (reason.isEmpty ? "" : " — \(reason)")
        case .clearPlans: return "Cancel all plans and go back to normal"
        case .workoutSoon: return "Start “Workout soon” (less insulin for the next while)"
        case .cancelWorkoutSoon: return "Cancel “Workout soon”"
        case .log(let kind): return "Log: \(kind.displayName)"
        case .siteChange(let location): return "Log a site change" + (location.map { " (\($0))" } ?? "")
        }
    }

    /// "18:30", "tomorrow 08:00" or "Mon 08:00".
    static func time(_ date: Date, now: Date, calendar: Calendar) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        let t = f.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return t }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) { return "tomorrow " + t }
        f.dateFormat = "EEE HH:mm"
        return f.string(from: date)
    }

    /// Checks a proposed action from Claude. Errors go back to Claude to fix or explain.
    static func parse(tool name: String, input: AOJSON, now: Date, range: ClosedRange<Double>, calendar: Calendar) -> Result<AOAssistantAction, AOAssistantError> {
        switch name {
        case "plan_adjustment":
            guard let percent = input["percent"]?.numberValue, percent.isFinite else {
                return .failure(AOAssistantError("percent is required (a number, e.g. 80)."))
            }
            let scale = (percent / 100 * 100).rounded() / 100
            guard range.contains(scale) else {
                return .failure(AOAssistantError("\(Int(percent))% is outside his limits (\(Int((range.lowerBound * 100).rounded()))%–\(Int((range.upperBound * 100).rounded()))%)."))
            }
            guard let minutes = input["minutes"]?.numberValue, minutes.isFinite,
                  minutes * 60 >= AOAssistantPlan.minDuration, minutes * 60 <= AOAssistantPlan.maxDuration else {
                return .failure(AOAssistantError("minutes is required, between \(Int(AOAssistantPlan.minDuration / 60)) and \(Int(AOAssistantPlan.maxDuration / 60))."))
            }
            var start = now
            if let text = input["starts_at"]?.stringValue, !text.trimmingCharacters(in: .whitespaces).isEmpty {
                let f = DateFormatter()
                f.calendar = calendar
                f.timeZone = calendar.timeZone
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = "yyyy-MM-dd HH:mm"
                guard let date = f.date(from: text.trimmingCharacters(in: .whitespaces)) else {
                    return .failure(AOAssistantError("starts_at must look like 2026-12-27 08:00 (his local time)."))
                }
                guard date >= now.addingTimeInterval(-10 * 60) else {
                    return .failure(AOAssistantError("starts_at is in the past."))
                }
                guard date <= now.addingTimeInterval(AOAssistantPlan.maxLead) else {
                    return .failure(AOAssistantError("Plans can start at most 48 hours ahead."))
                }
                start = max(date, now)
            }
            let reason = String((input["reason"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
            return .success(.plan(scale: scale, start: start, end: start.addingTimeInterval(minutes * 60), reason: reason))
        case "clear_plans": return .success(.clearPlans)
        case "start_workout_soon": return .success(.workoutSoon)
        case "cancel_workout_soon": return .success(.cancelWorkoutSoon)
        case "log_event":
            guard let raw = input["kind"]?.stringValue, let kind = AOLogKind(rawValue: raw) else {
                return .failure(AOAssistantError("kind must be one of: alcohol, illness, stress."))
            }
            return .success(.log(kind))
        case "log_site_change":
            let location = input["location"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .success(.siteChange(location: location.flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }))
        default:
            return .failure(AOAssistantError("Unknown action \(name)."))
        }
    }
}

// MARK: - Conversation

struct AOChatMessage: Codable, Equatable, Identifiable {
    enum Role: String, Codable { case user, assistant }
    var id = UUID()
    let role: Role
    /// Messages API content blocks (text, tool_use, tool_result).
    let content: [AOJSON]
    let date: Date
    /// Set for notes the app adds (an action confirmed or declined): shown as a small line.
    var note: String?

    static func userText(_ text: String, at date: Date) -> AOChatMessage {
        AOChatMessage(role: .user, content: [.object(["type": .string("text"), "text": .string(text)])], date: date)
    }

    static func appNote(_ shown: String, forClaude: String, at date: Date) -> AOChatMessage {
        AOChatMessage(role: .user, content: [.object(["type": .string("text"), "text": .string("[Note from the app] " + forClaude)])], date: date, note: shown)
    }

    var toolUseIDs: [String] {
        content.compactMap { $0["type"]?.stringValue == "tool_use" ? $0["id"]?.stringValue : nil }
    }

    var toolResultIDs: [String] {
        content.compactMap { $0["type"]?.stringValue == "tool_result" ? $0["tool_use_id"]?.stringValue : nil }
    }

    var text: String {
        content.compactMap { $0["type"]?.stringValue == "text" ? $0["text"]?.stringValue : nil }.joined(separator: "\n")
    }
}

struct AOChatAction: Codable, Equatable, Identifiable {
    enum Status: String, Codable { case pending, done, declined, failed }
    /// The tool_use id it came from.
    let id: String
    let action: AOAssistantAction
    let summary: String
    var status: Status
    var result: String?
}

/// The conversation, kept in a file (it can be longer than UserDefaults should hold).
struct AOChatLog: Codable, Equatable {
    var messages: [AOChatMessage] = []
    var actions: [AOChatAction] = []

    static let maxMessages = 300

    private static var url: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClaudeChat.json")
    }

    static func load() -> AOChatLog {
        guard let url, let data = try? Data(contentsOf: url),
              let log = try? JSONDecoder().decode(AOChatLog.self, from: data) else { return AOChatLog() }
        return log
    }

    func save() {
        guard let url = Self.url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var trimmed = self
        if trimmed.messages.count > Self.maxMessages {
            trimmed.messages = Array(trimmed.messages.suffix(Self.maxMessages))
            let ids = Set(trimmed.messages.flatMap(\.toolUseIDs))
            trimmed.actions = trimmed.actions.filter { ids.contains($0.id) }
        }
        if let data = try? JSONEncoder().encode(trimmed) { try? data.write(to: url, options: .atomic) }
    }

    func action(_ id: String) -> AOChatAction? { actions.first { $0.id == id } }
}

// MARK: - What the app gives Claude

protocol AOAssistantHost: AnyObject {
    /// The same picture the automatic decisions get, plus the current status.
    func assistantStatus() async -> String
    /// One line per setting that matters (adaptive on/off, mode, Claude mode, limits).
    func assistantSettings() -> String
    /// Day-by-day summary and hourly pattern for the last `days` days.
    func assistantHistory(days: Int) async -> String
    func assistantRange() -> ClosedRange<Double>
    func assistantMemory() -> [AOMemoryNote]
    func assistantRemember(_ text: String) -> Result<AOMemoryNote, AOAssistantError>
    func assistantForget(_ id: String) -> Bool
    func assistantPlans() -> [AOAssistantPlan]
    func assistantDecisions() -> [AOClaudeDecision]
    /// Only called after you confirm. Returns what happened, in a sentence.
    func assistantPerform(_ action: AOAssistantAction) async -> Result<String, AOAssistantError>
}

// MARK: - Prompt and tools

enum AOAssistantPrompt {
    static let instructions = """
    You are Claude, inside Alan's personal build of Loop, an automated insulin delivery app. He has \
    type 1 diabetes. He opens this chat to ask about his dosing, understand what the app is doing, \
    plan ahead (rides, meals out, late nights, sick days) and make changes.

    About him: Dexcom CGM; no Apple Watch; bikes to the office on some weekdays (rides lower his \
    needs for hours); his logged carb counts are unreliable; his insulin resistance varies with \
    infusion site, stress and other things. His priority is fewer highs without more lows. He is a \
    designer, not an engineer or clinician: answer in plain language, short and direct, with the \
    numbers that matter. mg/dL unless he uses mmol/L.

    How the app works: Loop doses every 5 minutes from his settings. On top, "Adaptive Adjustments" \
    sets an insulin-needs percentage (100% normal; 80% about 20% less insulin; it scales basal, \
    correction factor and carb ratio). The percentage comes from learned patterns, or from Claude \
    when something needs a decision and Claude mode is on (those are "decisions"; when glucose is steady it isn't asked), or from a plan he confirmed here. \
    Guards in code always apply: his lowest/highest limits, no increase while low or falling or with a \
    suspected site problem, increases at most 5% per update, above 120% only when glucose is 140+ \
    without lots of insulin on board, and his own overrides and presets always win.

    Tools: read-only tools (get_status, get_history, get_decisions) run at once; use them instead of \
    guessing, and never invent numbers. remember/forget manage your memory: short notes that persist \
    across conversations and are also shown to the automatic decisions. Remember durable facts and \
    preferences he states (routines, how his body responds, what he wants you to watch for), not \
    passing details. Action tools (plan_adjustment, clear_plans, start_workout_soon, \
    cancel_workout_soon, log_event, log_site_change) never act directly: each shows him a card to \
    confirm, and the outcome appears later as a note from the app. Say what you proposed and why; \
    don't claim it's done until a note says so. Propose an action only when he asks for a change or \
    clearly agrees to one.

    Limits: you never choose, give or recommend a specific insulin dose or bolus, and you can't change \
    temp basals, settings (correction factor, carb ratio, basal schedule, targets) or limits. If he \
    asks, explain what to consider and suggest he discuss setting changes with his care team. For \
    anything urgent (severe low, ketones, feeling very unwell) tell him to treat it and get help now, \
    not to wait for the app. Be careful with increases: corrections above 180 were often followed by \
    lows when insulin already on board landed late.
    """

    static func context(now: Date, calendar: Calendar, status: String, settings: String, memory: [AOMemoryNote],
                        plans: [AOAssistantPlan], decisions: [AOClaudeDecision]) -> String {
        var lines: [String] = []
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm (EEEE)"
        lines.append("Right now: \(f.string(from: now)), his local time.")
        lines.append("Settings: \(settings)")
        lines.append("")
        lines.append("Memory (id: note):")
        lines.append(memory.isEmpty ? "(empty)" : memory.map { "\($0.id): \($0.text)" }.joined(separator: "\n"))
        lines.append("")
        let current = plans.filter { $0.end > now }
        lines.append("Plans he confirmed:")
        lines.append(current.isEmpty ? "(none)" : current.map {
            "\(Int(($0.scale * 100).rounded()))% from \(AOAssistantAction.time($0.start, now: now, calendar: calendar)) to \(AOAssistantAction.time($0.end, now: now, calendar: calendar))" + ($0.reason.isEmpty ? "" : " (\($0.reason))")
        }.joined(separator: "\n"))
        lines.append("")
        let recent = decisions.filter { $0.date > now.addingTimeInterval(-2 * 3600) }.suffix(12)
        lines.append("Automatic decisions, last 2 h:")
        lines.append(recent.isEmpty ? "(none)" : recent.map { decisionLine($0, calendar: calendar) }.joined(separator: "\n"))
        lines.append("")
        lines.append("Current picture:")
        lines.append(status)
        return lines.joined(separator: "\n")
    }

    static func decisionLine(_ d: AOClaudeDecision, calendar: Calendar) -> String {
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        let g = d.glucose.map { " at \(Int($0.rounded())) mg/dL" } ?? ""
        return "\(f.string(from: d.date)) \(Int((d.scale * 100).rounded()))%\(g): \(d.reason)"
    }

    private static func tool(_ name: String, _ description: String, _ properties: [String: [String: Any]] = [:], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "input_schema": schema]
    }

    private static func prop(_ type: String, _ description: String? = nil, extra: [String: Any] = [:]) -> [String: Any] {
        var p: [String: Any] = ["type": type]
        if let description { p["description"] = description }
        for (k, v) in extra { p[k] = v }
        return p
    }

    static let tools: [[String: Any]] = [
        tool("get_status", "His current glucose (last 3 h), insulin on board, recent boluses and carbs, Loop's forecast, detected signals and what Adaptive Adjustments is doing now."),
        tool("get_history", "Day-by-day glucose summary (time in range 70-180, below 70, above 180, average, insulin) and the median by hour of day, for the last N days.",
             ["days": prop("integer", extra: ["minimum": 1, "maximum": 30])], required: ["days"]),
        tool("get_decisions", "The automatic decisions (percentage, glucose, reason) over the last N hours, up to 48.",
             ["hours": prop("number", extra: ["minimum": 1, "maximum": 48])], required: ["hours"]),
        tool("remember", "Save a short durable note to memory (under 300 characters). Shown to him in the app, used in future chats and by the automatic decisions.",
             ["note": prop("string")], required: ["note"]),
        tool("forget", "Delete a memory note by its id.", ["id": prop("string")], required: ["id"]),
        tool("plan_adjustment", "Propose an insulin-needs percentage for a time window, now or later (he confirms on a card). It replaces the learned patterns and Claude's automatic decisions for that window; protective reductions (rides, moving around) still apply on top, and all guards apply. Replaces any plan it overlaps.",
             ["percent": prop("number", "e.g. 80 for 20% less insulin. Must be within his limits."),
              "minutes": prop("number", "How long, 15 to 360."),
              "starts_at": prop("string", "Local start time 'YYYY-MM-DD HH:mm', up to 48 h ahead. Omit to start now."),
              "reason": prop("string", "A few words, shown to him, e.g. 'ride to work'.")],
             required: ["percent", "minutes", "reason"]),
        tool("clear_plans", "Propose cancelling all current and upcoming plans (he confirms)."),
        tool("start_workout_soon", "Propose starting 'Workout soon': less insulin for up to 2 hours before exercise (he confirms)."),
        tool("cancel_workout_soon", "Propose cancelling 'Workout soon' (he confirms)."),
        tool("log_event", "Propose logging alcohol, feeling sick (illness) or stress; the app learns how these affect him (he confirms).",
             ["kind": prop("string", extra: ["enum": ["alcohol", "illness", "stress"]])], required: ["kind"]),
        tool("log_site_change", "Propose logging an infusion site change, optionally with the body location (he confirms).",
             ["location": prop("string")]),
    ]

    /// Short label for a read-only tool call, shown as a chip in the conversation.
    static func chipLabel(tool: String, input: AOJSON?) -> String {
        switch tool {
        case "get_status": return "Checked your numbers"
        case "get_history":
            let days = Int(input?["days"]?.numberValue ?? 7)
            return "Looked at the last \(days) day\(days == 1 ? "" : "s")"
        case "get_decisions": return "Looked at recent decisions"
        case "remember": return "Remembered: " + (input?["note"]?.stringValue ?? "")
        case "forget": return "Forgot a note"
        default: return tool
        }
    }
}

// MARK: - Request building

enum AOAssistantRequest {
    static let historyLimit = 40

    /// The recent conversation in Messages API form: starts at one of your messages, same-role
    /// neighbours merged, and every tool call answered (an interrupted one gets an error result).
    static func messages(_ log: [AOChatMessage], limit: Int = historyLimit) -> [[String: Any]] {
        var recent = Array(log.suffix(limit))
        while let first = recent.first, first.role != .user || !first.toolResultIDs.isEmpty {
            recent.removeFirst()
        }
        var out: [(role: AOChatMessage.Role, content: [AOJSON])] = []
        func append(_ role: AOChatMessage.Role, _ content: [AOJSON]) {
            if let last = out.last, last.role == role {
                // Tool results must come first in a user turn.
                let merged = last.content + content
                let results = merged.filter { $0["type"]?.stringValue == "tool_result" }
                let rest = merged.filter { $0["type"]?.stringValue != "tool_result" }
                out[out.count - 1].content = results + rest
            } else {
                out.append((role, content))
            }
        }
        // Claude's reasoning ("thinking") is signed against the exact system prompt it was written
        // under, and ours carries the live picture, so it's only valid within the turn that made it.
        // Earlier turns' reasoning is left out (the API accepts that; sending it back is refused).
        let turnStart = recent.lastIndex { $0.role == .user && $0.toolResultIDs.isEmpty } ?? 0
        for (i, m) in recent.enumerated() {
            var content = m.content
            if m.role == .assistant && i < turnStart {
                content = content.filter { !isThinking($0) }
                if content.isEmpty { continue }
            }
            append(m.role, content)
            let ids = m.toolUseIDs
            if m.role == .assistant, !ids.isEmpty {
                let answered = Set(i + 1 < recent.count ? recent[i + 1].toolResultIDs : [])
                let missing = ids.filter { !answered.contains($0) }
                if !missing.isEmpty {
                    append(.user, missing.map { toolResult(id: $0, text: "Not run (interrupted).", isError: true) })
                }
            }
        }
        return out.map { ["role": $0.role.rawValue, "content": $0.content.map(\.any)] }
    }

    static func isThinking(_ block: AOJSON) -> Bool {
        let type = block["type"]?.stringValue
        return type == "thinking" || type == "redacted_thinking"
    }

    static func toolResult(id: String, text: String, isError: Bool = false) -> AOJSON {
        var o: [String: AOJSON] = ["type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(text)]
        if isError { o["is_error"] = .bool(true) }
        return .object(o)
    }

    static func body(model: String, context: String, messages: [[String: Any]]) -> Data? {
        let cached: [String: Any] = ["type": "text", "text": AOAssistantPrompt.instructions, "cache_control": ["type": "ephemeral"]]
        let live: [String: Any] = ["type": "text", "text": context]
        let body: [String: Any] = [
            "model": model,
            "max_tokens": 8000,   // includes the model's reasoning
            "system": [cached, live],
            "tools": AOAssistantPrompt.tools,
            "messages": messages,
        ]
        return try? JSONSerialization.data(withJSONObject: body)
    }
}

// MARK: - One turn: ask, run read-only tools, ask again, until Claude answers

struct AOAssistantTurn {
    var messages: [AOChatMessage] = []
    var actions: [AOChatAction] = []
    var error: String?
}

enum AOAssistantEngine {
    static let maxRounds = 6
    typealias Send = (Data) async throws -> Data

    static func run(log: AOChatLog, host: AOAssistantHost, model: String, calendar: Calendar = .current,
                    now: @escaping () -> Date = { Date() }, send: Send) async -> AOAssistantTurn {
        var turn = AOAssistantTurn()
        var all = log.messages
        // The live picture is read once per turn, so the system prompt stays the same while Claude
        // uses tools (its reasoning within the turn stays valid, and the prompt cache keeps working).
        let context = AOAssistantPrompt.context(now: now(), calendar: calendar, status: await host.assistantStatus(),
                                                settings: host.assistantSettings(), memory: host.assistantMemory(),
                                                plans: host.assistantPlans(), decisions: host.assistantDecisions())
        for _ in 0..<maxRounds {
            guard let body = AOAssistantRequest.body(model: model, context: context, messages: AOAssistantRequest.messages(all)) else {
                turn.error = "Couldn't build the request."
                return turn
            }
            let data: Data
            do { data = try await send(body) } catch {
                turn.error = error.localizedDescription
                return turn
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                turn.error = "Unreadable reply."
                return turn
            }
            if let err = object["error"] as? [String: Any] {
                turn.error = (err["message"] as? String) ?? "API error"
                return turn
            }
            let blocks = ((object["content"] as? [Any]) ?? []).map { AOJSON(any: $0) }
            let reply = AOChatMessage(role: .assistant, content: blocks, date: now())
            all.append(reply)
            turn.messages.append(reply)

            let uses = blocks.filter { $0["type"]?.stringValue == "tool_use" }
            guard (object["stop_reason"] as? String) == "tool_use", !uses.isEmpty else {
                if reply.text.isEmpty { turn.error = "The answer was cut off. Try again, or ask for something shorter." }
                return turn
            }

            var results: [AOJSON] = []
            for use in uses {
                guard let id = use["id"]?.stringValue, let name = use["name"]?.stringValue else { continue }
                let input = use["input"] ?? .object([:])
                let (text, isError, action) = await runTool(name: name, id: id, input: input, host: host, now: now(), calendar: calendar)
                if let action { turn.actions.append(action) }
                results.append(AOAssistantRequest.toolResult(id: id, text: text, isError: isError))
            }
            let resultMessage = AOChatMessage(role: .user, content: results, date: now())
            all.append(resultMessage)
            turn.messages.append(resultMessage)
        }
        turn.error = "Claude needed too many steps; ask again more simply."
        return turn
    }

    static func runTool(name: String, id: String, input: AOJSON, host: AOAssistantHost, now: Date,
                        calendar: Calendar) async -> (text: String, isError: Bool, action: AOChatAction?) {
        switch name {
        case "get_status":
            return (await host.assistantStatus(), false, nil)
        case "get_history":
            let days = min(max(Int(input["days"]?.numberValue ?? 7), 1), 30)
            return (await host.assistantHistory(days: days), false, nil)
        case "get_decisions":
            let hours = min(max(input["hours"]?.numberValue ?? 6, 1), 48)
            let list = host.assistantDecisions().filter { $0.date > now.addingTimeInterval(-hours * 3600) }
            return (list.isEmpty ? "No decisions in that time." : list.map { AOAssistantPrompt.decisionLine($0, calendar: calendar) }.joined(separator: "\n"), false, nil)
        case "remember":
            switch host.assistantRemember(input["note"]?.stringValue ?? "") {
            case .success(let note): return ("Remembered as \(note.id).", false, nil)
            case .failure(let error): return (error.message, true, nil)
            }
        case "forget":
            let noteID = input["id"]?.stringValue ?? ""
            return host.assistantForget(noteID) ? ("Forgotten.", false, nil) : ("No note with id \(noteID).", true, nil)
        default:
            guard AOAssistantAction.toolNames.contains(name) else { return ("Unknown tool \(name).", true, nil) }
            switch AOAssistantAction.parse(tool: name, input: input, now: now, range: host.assistantRange(), calendar: calendar) {
            case .success(let action):
                let summary = action.summary(now: now, calendar: calendar)
                let card = AOChatAction(id: id, action: action, summary: summary, status: .pending, result: nil)
                return ("Shown to him as a card to confirm: \(summary). Nothing has changed yet; his decision will appear as a note from the app.", false, card)
            case .failure(let error):
                return (error.message, true, nil)
            }
        }
    }

    /// The Messages API over HTTPS with his key.
    static func urlSessionSend(key: String) -> Send {
        { body in
            guard let url = URL(string: "https://api.anthropic.com/v1/messages") else { throw AOAssistantError("Bad URL") }
            var request = URLRequest(url: url, timeoutInterval: 90)
            request.httpMethod = "POST"
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = body
            let (data, _) = try await URLSession.shared.data(for: request)
            return data
        }
    }
}

extension AOAssistantError: LocalizedError {
    var errorDescription: String? { message }
}
