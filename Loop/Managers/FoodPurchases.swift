//
//  FoodPurchases.swift
//  Loop
//
//  After an Apple Pay purchase at a coffee shop or restaurant, two things happen:
//   - The adaptive layer raises insulin needs a little and lowers the target for a while. Glucose
//     still decides how much insulin is given, because a purchase can't show who ate the food.
//   - A notification offers to log the carbs and give the bolus Loop recommends for them. That only
//     happens after a tap, never for more than the units shown, and it ends the automatic part.
//
//  A Shortcuts automation (Wallet) passes the merchant and amount to LogPurchaseIntent.
//

import AppIntents
import Foundation
import HealthKit
import LoopKit
import UserNotifications
import os.log

// MARK: - Model

enum FoodPlaceKind: String, Codable, CaseIterable {
    case coffeeShop, restaurant, ignored
}

enum FoodPurchaseSize: String, Codable {
    case coffee, coffeeAndFood, meal

    var displayName: String {
        switch self {
        case .coffee: return "coffee"
        case .coffeeAndFood: return "coffee and a pastry"
        case .meal: return "a meal"
        }
    }

    var foodType: String {
        switch self {
        case .coffee: return "☕️"
        case .coffeeAndFood: return "☕️🥐"
        case .meal: return "🍽"
        }
    }

    /// The other answer worth offering
    var alternative: FoodPurchaseSize? {
        switch self {
        case .coffee: return .coffeeAndFood
        case .coffeeAndFood: return .coffee
        case .meal: return nil
        }
    }
}

struct FoodPurchaseSettings: Codable, Equatable {
    var isEnabled = false
    /// Above this amount, a coffee shop purchase usually includes food
    var foodThreshold: Double = 10
    /// Insulin needs for each kind of purchase (1.2 = 120%). The adaptive layer's own limits still cap the total.
    var coffeeScale: Double = 1.1
    var coffeeAndFoodScale: Double = 1.2
    var mealScale: Double = 1.2
    /// How far to lower the target for a pastry or a meal, in mg/dL. Coffee alone leaves it as it is.
    var targetDrop: Double = 10
    var duration: TimeInterval = 2 * 3600
    /// Carbs to log for each kind of purchase, after a tap
    var coffeeGrams: Double = 10
    var coffeeAndFoodGrams: Double = 40
    var mealGrams: Double = 50

    func grams(for size: FoodPurchaseSize) -> Double {
        switch size {
        case .coffee: return coffeeGrams
        case .coffeeAndFood: return coffeeAndFoodGrams
        case .meal: return mealGrams
        }
    }
}

struct FoodPlace: Codable, Equatable {
    var name: String
    var kind: FoodPlaceKind
    var lastSeen: Date
}

struct FoodPurchase: Codable, Equatable {
    struct Outcome: Codable, Equatable {
        let rise: Double
        let lowest: Double
    }

    let id: String
    let placeKey: String
    let amount: Double?
    let size: FoodPurchaseSize
    let date: Date
    /// "Not eating this"
    var cancelled = false
    /// What was logged after a tap. The automatic part stops, because carbs and a bolus cover it.
    var loggedSize: FoodPurchaseSize?
    /// What glucose did afterwards, filled in about 4 hours later
    var outcome: Outcome?
}

struct FoodPurchaseState: Codable, Equatable {
    var settings = FoodPurchaseSettings()
    var places: [String: FoodPlace] = [:]
    var purchases: [FoodPurchase] = []
}

// MARK: - Rules

enum FoodPurchaseRules {
    static let scaleRange: ClosedRange<Double> = 1.0...1.3
    static let targetDropRange: ClosedRange<Double> = 0...20
    static let durationRange: ClosedRange<TimeInterval> = 3600...(3 * 3600)
    /// The target is never lowered below this, in mg/dL
    static let lowestTarget: Double = 90
    /// No increase below this glucose, or when falling faster than this per minute. Stricter than the
    /// adaptive layer's own low protection, because nothing confirms that food was eaten.
    static let minimumGlucose: Double = 100
    static let fallingRate: Double = -1
    static let glucoseStaleAfter: TimeInterval = 15 * 60
    /// The same purchase reported twice within this time counts once
    static let repeatWindow: TimeInterval = 5 * 60
    /// Carbs logged or a bolus given from this long before the purchase already cover it
    static let coveredWindow: TimeInterval = 30 * 60
    static let lowGlucose: Double = 70
    static let purchasesKept = 200
    static let gramsRange: ClosedRange<Double> = 1...100
    /// After this long, one tap no longer logs or boluses
    static let oneTapLimit: TimeInterval = 60 * 60
    static let declinesBeforeIgnoring = 3

    private static let coffeeWords = ["coffee", "cafe", "caffe", "espresso", "roaster", "starbucks", "dunkin", "bakery",
                                      "boulangerie", "patisserie", "bagel", "donut", "doughnut", "tea house", "matcha"]

    // MARK: Reading a purchase

    static func key(for merchant: String) -> String {
        merchant.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "$12.40", "12,40 €" and "1,234.50" as a number. Nil when missing or zero, which Wallet sometimes sends.
    static func amount(from text: String?) -> Double? {
        guard let text else { return nil }
        let kept = text.filter { ("0"..."9").contains($0) || $0 == "." || $0 == "," }
        var digits = kept
        var fraction = ""
        if let separator = kept.lastIndex(where: { $0 == "." || $0 == "," }) {
            let tail = kept[kept.index(after: separator)...]
            if (1...2).contains(tail.count) {
                fraction = String(tail)
                digits = String(kept[..<separator])
            }
        }
        digits.removeAll { $0 == "." || $0 == "," }
        guard let value = Double((digits.isEmpty ? "0" : digits) + "." + (fraction.isEmpty ? "0" : fraction)), value > 0 else { return nil }
        return text.contains("-") || text.contains("−") ? -value : value
    }

    /// First guess for a new place. It can be changed in settings.
    static func guessKind(merchantKey: String) -> FoodPlaceKind {
        coffeeWords.contains { merchantKey.contains($0) } ? .coffeeShop : .restaurant
    }

    /// The amount decides, until three or more logged purchases like this one at this place mostly say otherwise.
    static func size(kind: FoodPlaceKind, placeKey: String, amount: Double?, settings: FoodPurchaseSettings, history: [FoodPurchase]) -> FoodPurchaseSize? {
        // An unknown amount counts as the smaller order
        func isOver(_ amount: Double?) -> Bool { (amount ?? 0) > settings.foodThreshold }
        switch kind {
        case .ignored:
            return nil
        case .restaurant:
            return .meal
        case .coffeeShop:
            let logged = history
                .filter { $0.placeKey == placeKey && isOver($0.amount) == isOver(amount) }
                .compactMap(\.loggedSize)
                .filter { $0 != .meal }
                .suffix(5)
            if logged.count >= 3 {
                let withFood = logged.filter { $0 == .coffeeAndFood }.count
                if withFood * 2 > logged.count { return .coffeeAndFood }
                if withFood * 2 < logged.count { return .coffee }
            }
            return isOver(amount) ? .coffeeAndFood : .coffee
        }
    }

    static func shouldIgnore(placeKey: String, history: [FoodPurchase]) -> Bool {
        let last = history.filter { $0.placeKey == placeKey }.suffix(declinesBeforeIgnoring)
        return last.count == declinesBeforeIgnoring && last.allSatisfy(\.cancelled)
    }

    // MARK: One tap

    enum Answer: Equatable {
        case log, tooLate, alreadyCovered, invalidCarbs
    }

    static func answer(to purchase: FoodPurchase, grams: Double, now: Date, carbDates: [Date], bolusDates: [Date]) -> Answer {
        guard gramsRange.contains(grams) else { return .invalidCarbs }
        guard now.timeIntervalSince(purchase.date) <= oneTapLimit else { return .tooLate }
        return isCovered(purchase, carbDates: carbDates, bolusDates: bolusDates) ? .alreadyCovered : .log
    }

    /// Carbs or a manual bolus entered around or since the purchase
    static func isCovered(_ purchase: FoodPurchase, carbDates: [Date], bolusDates: [Date]) -> Bool {
        (carbDates + bolusDates).contains { $0 >= purchase.date.addingTimeInterval(-coveredWindow) }
    }

    /// Never more than the units shown on the button that was tapped, or than Loop recommends now
    static func unitsToGive(shown: Double, recommendedNow: Double?, maximumBolus: Double?) -> Double {
        guard let recommendedNow, let maximumBolus else { return 0 }
        return max(0, min(shown, recommendedNow, maximumBolus))
    }

    // MARK: What it does

    struct Plan: Equatable {
        var scale: Double
        var targetDrop: Double
    }

    /// The settings for this size, eased off for a place where lows followed similar purchases.
    /// This only ever learns to do less.
    static func plan(for purchase: FoodPurchase, settings: FoodPurchaseSettings, history: [FoodPurchase]) -> Plan? {
        let scale: Double
        switch purchase.size {
        case .coffee: scale = settings.coffeeScale
        case .coffeeAndFood: scale = settings.coffeeAndFoodScale
        case .meal: scale = settings.mealScale
        }
        var plan = Plan(scale: min(max(scale, scaleRange.lowerBound), scaleRange.upperBound),
                        targetDrop: purchase.size == .coffee ? 0 : min(max(settings.targetDrop, targetDropRange.lowerBound), targetDropRange.upperBound))

        let lows = history
            .filter { $0.placeKey == purchase.placeKey && $0.size == purchase.size && !$0.cancelled && $0.loggedSize == nil && $0.date < purchase.date }
            .compactMap(\.outcome)
            .suffix(5)
            .filter { $0.lowest < lowGlucose }
            .count
        if lows >= 3 { return nil }
        if lows == 2 {
            plan.scale = 1 + (plan.scale - 1) / 2
            plan.targetDrop /= 2
        }
        return plan
    }

    struct Conditions {
        var now: Date
        var glucose: [AOGlucosePoint]
        var siteFailureSuspected = false
        /// A recent or expected workout, alcohol, or a raised target
        var needsLessInsulin = false
        var highInsulinOnBoard = false
        /// Carbs logged or a manual bolus given around or since the purchase
        var alreadyCovered = false
    }

    /// Why a purchase shouldn't raise insulin right now, or nil if it may
    static func blocked(_ c: Conditions) -> String? {
        let sorted = c.glucose.filter { $0.date <= c.now }.sorted { $0.date < $1.date }
        guard let latest = sorted.last, c.now.timeIntervalSince(latest.date) <= glucoseStaleAfter else { return "no recent glucose" }
        guard latest.mgdl >= minimumGlucose else { return "glucose under \(Int(minimumGlucose))" }
        if let previous = sorted.dropLast().last(where: { latest.date.timeIntervalSince($0.date) >= 4 * 60 }),
           (latest.mgdl - previous.mgdl) / (latest.date.timeIntervalSince(previous.date) / 60) <= fallingRate {
            return "glucose falling"
        }
        if c.siteFailureSuspected { return "possible site problem" }
        if c.needsLessInsulin { return "activity or another low protection" }
        if c.highInsulinOnBoard { return "plenty of insulin on board" }
        if c.alreadyCovered { return "carbs or a bolus already entered" }
        return nil
    }

    /// The scheduled range moved down, or nil if it's already at the lowest allowed
    static func loweredTarget(_ scheduled: ClosedRange<Double>, drop: Double) -> ClosedRange<Double>? {
        let lower = max(lowestTarget, scheduled.lowerBound - drop)
        let shift = scheduled.lowerBound - lower
        guard shift >= 1 else { return nil }
        return lower...(scheduled.upperBound - shift)
    }

    /// What glucose did after a purchase. Nil when there are too few readings to tell.
    static func outcome(of purchase: FoodPurchase, glucose: [AOGlucosePoint]) -> FoodPurchase.Outcome? {
        let start = purchase.date
        let before = glucose.filter { $0.date <= start && start.timeIntervalSince($0.date) <= glucoseStaleAfter }.max { $0.date < $1.date }
        let after = glucose.filter { $0.date > start && $0.date <= start.addingTimeInterval(4 * 3600) }
        guard let before, after.count >= 36, let lowest = after.map(\.mgdl).min(),
              let peak = after.filter({ $0.date <= start.addingTimeInterval(3 * 3600) }).map(\.mgdl).max() else { return nil }
        return FoodPurchase.Outcome(rise: max(0, peak - before.mgdl), lowest: lowest)
    }
}

// MARK: - Store

@MainActor
final class FoodPurchases: ObservableObject {
    static let shared = FoodPurchases()

    nonisolated static let notificationPrefix = "com.loopkit.Loop.foodPurchase"
    nonisolated private static let notFoodAction = notificationPrefix + ".notFood"
    nonisolated private static let logActionPrefix = notificationPrefix + ".log."
    private static let stateKey = "com.loopkit.Loop.FoodPurchases.state"

    @Published private(set) var state: FoodPurchaseState {
        didSet {
            if let data = try? JSONEncoder().encode(state) {
                UserDefaults.standard.set(data, forKey: Self.stateKey)
            }
        }
    }

    private weak var deviceManager: DeviceDataManager?
    private let log = OSLog(subsystem: "com.loopkit.Loop", category: "FoodPurchases")

    private init() {
        state = UserDefaults.standard.data(forKey: Self.stateKey)
            .flatMap { try? JSONDecoder().decode(FoodPurchaseState.self, from: $0) } ?? FoodPurchaseState()
    }

    func configure(deviceManager: DeviceDataManager) {
        self.deviceManager = deviceManager
    }

    func updateSettings(_ change: (inout FoodPurchaseSettings) -> Void) {
        change(&state.settings)
        updateDosing()
    }

    func setKind(_ kind: FoodPlaceKind, forPlace key: String) {
        state.places[key]?.kind = kind
        // Start the count of "not eating this" over
        if kind != .ignored { state.purchases.removeAll { $0.placeKey == key && $0.cancelled } }
        updateDosing()
    }

    func cancel(_ id: String) {
        guard let index = state.purchases.firstIndex(where: { $0.id == id }) else { return }
        guard state.purchases[index].loggedSize == nil else { return }
        state.purchases[index].cancelled = true
        let key = state.purchases[index].placeKey
        if FoodPurchaseRules.shouldIgnore(placeKey: key, history: state.purchases) {
            state.places[key]?.kind = .ignored
        }
        updateDosing()
    }

    private func updateDosing() {
        Task { await AdaptiveOverrideManager.shared?.update() }
    }

    // MARK: Read by the adaptive layer

    /// The purchase with the strongest effect that's still within its time
    func active(at now: Date = Date()) -> (purchase: FoodPurchase, plan: FoodPurchaseRules.Plan)? {
        let settings = state.settings
        guard settings.isEnabled else { return nil }
        return state.purchases
            .filter { !$0.cancelled && $0.loggedSize == nil && $0.date <= now && now.timeIntervalSince($0.date) < settings.duration && state.places[$0.placeKey]?.kind != .ignored }
            .compactMap { purchase in
                FoodPurchaseRules.plan(for: purchase, settings: settings, history: state.purchases).map { (purchase: purchase, plan: $0) }
            }
            .max { $0.plan.scale < $1.plan.scale }
    }

    func recordOutcomes(glucose: [AOGlucosePoint], now: Date) {
        var purchases = state.purchases
        for index in purchases.indices where purchases[index].outcome == nil {
            let age = now.timeIntervalSince(purchases[index].date)
            guard age >= 4 * 3600, age < 24 * 3600 else { continue }
            purchases[index].outcome = FoodPurchaseRules.outcome(of: purchases[index], glucose: glucose)
        }
        if purchases != state.purchases { state.purchases = purchases }
    }

    // MARK: Purchase

    func receive(merchant: String?, amountText: String?, now: Date = Date()) async {
        let settings = state.settings
        guard settings.isEnabled else { return }

        let name = (merchant ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = FoodPurchaseRules.key(for: name)
        let amount = FoodPurchaseRules.amount(from: amountText)
        // Without a merchant there's nothing to show it was food. A negative amount is a refund.
        guard !key.isEmpty, (amount ?? 0) >= 0 else {
            log.default("Purchase skipped: no merchant, or a refund")
            return
        }

        let kind = state.places[key]?.kind ?? FoodPurchaseRules.guessKind(merchantKey: key)
        state.places[key] = FoodPlace(name: name, kind: kind, lastSeen: now)

        let isRepeat = state.purchases.contains {
            $0.placeKey == key && $0.amount == amount && abs(now.timeIntervalSince($0.date)) < FoodPurchaseRules.repeatWindow
        }
        guard !isRepeat, let size = FoodPurchaseRules.size(kind: kind, placeKey: key, amount: amount, settings: settings, history: state.purchases) else { return }

        let purchase = FoodPurchase(id: Self.notificationPrefix + "." + UUID().uuidString, placeKey: key, amount: amount, size: size, date: now)
        state.purchases = Array((state.purchases + [purchase]).suffix(FoodPurchaseRules.purchasesKept))

        // The bolus is worked out before the adaptive layer reacts, so the two don't add up
        await ask(about: purchase, name: name, settings: settings)
        await AdaptiveOverrideManager.shared?.update()
    }

    private func ask(about purchase: FoodPurchase, name: String, settings: FoodPurchaseSettings) async {
        let sizes = [purchase.size, purchase.size.alternative].compactMap { $0 }
        var userInfo: [String: Any] = [:]
        var actions: [UNNotificationAction] = []
        for size in sizes {
            let grams = settings.grams(for: size)
            let units = await recommendedBolus(for: entry(grams: grams, size: size, date: purchase.date)) ?? 0
            userInfo[size.rawValue + ".grams"] = grams
            userInfo[size.rawValue + ".units"] = units
            let label: String
            switch size {
            case purchase.size: label = "Log"
            case .coffee: label = "Just coffee:"
            case .coffeeAndFood: label = "With a pastry:"
            case .meal: label = "Meal:"
            }
            let bolus = units > 0 ? " + bolus \(Self.format(units)) U" : ""
            actions.append(UNNotificationAction(identifier: Self.logActionPrefix + size.rawValue, title: "\(label) \(Int(grams)) g\(bolus)",
                                                options: .authenticationRequired))
        }
        actions.append(UNNotificationAction(identifier: Self.notFoodAction, title: "Not eating this", options: []))

        // Setting categories replaces the whole list, so keep the ones already there.
        // Each question has its own, because the buttons show that question's carbs and units.
        let center = UNUserNotificationCenter.current()
        let current = Set(state.purchases.filter { purchase.date.timeIntervalSince($0.date) < FoodPurchaseRules.oneTapLimit }.map(\.id))
        var categories = await center.notificationCategories()
        categories = categories.filter { !$0.identifier.hasPrefix(Self.notificationPrefix) || current.contains($0.identifier) }
        categories.insert(UNNotificationCategory(identifier: purchase.id, actions: actions, intentIdentifiers: [], options: []))
        center.setNotificationCategories(categories)

        let content = UNMutableNotificationContent()
        content.title = name
        content.body = "Looks like \(purchase.size.displayName), about \(Int(settings.grams(for: purchase.size))) g. Hold to log it and bolus, or tap to change the amount."
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = purchase.id
        content.userInfo = userInfo
        do {
            try await center.add(UNNotificationRequest(identifier: purchase.id, content: content, trigger: nil))
        } catch {
            log.error("Couldn't ask about a purchase: %{public}@", String(describing: error))
        }
    }

    // MARK: Answer

    nonisolated static func handles(_ response: UNNotificationResponse) -> Bool {
        response.notification.request.identifier.hasPrefix(notificationPrefix)
    }

    /// Handles a tap on the question. Returns carbs to open in the carb screen when the person tapped to change them.
    func handle(requestID: String, action: String, userInfo: [AnyHashable: Any], now: Date = Date()) async -> NewCarbEntry? {
        guard let index = state.purchases.firstIndex(where: { $0.id == requestID }) else { return nil }
        let purchase = state.purchases[index]
        guard !purchase.cancelled, purchase.loggedSize == nil else { return nil }

        if action == UNNotificationDefaultActionIdentifier {
            let grams = userInfo[purchase.size.rawValue + ".grams"] as? Double
            return grams.map { entry(grams: $0, size: purchase.size, date: purchase.date) }
        }
        if action == Self.notFoodAction {
            cancel(requestID)
            return nil
        }
        guard action.hasPrefix(Self.logActionPrefix),
              let size = FoodPurchaseSize(rawValue: String(action.dropFirst(Self.logActionPrefix.count))),
              let grams = userInfo[size.rawValue + ".grams"] as? Double,
              let shownUnits = userInfo[size.rawValue + ".units"] as? Double
        else { return nil }

        // Marked before anything is sent, so one purchase can't be logged or bolused twice
        state.purchases[index].loggedSize = size
        if let problem = await logAndBolus(purchase, size: size, grams: grams, shownUnits: shownUnits, now: now) {
            if let index = state.purchases.firstIndex(where: { $0.id == requestID }) { state.purchases[index].loggedSize = nil }
            await tell("Nothing logged, no bolus", problem)
        }
        updateDosing()
        return nil
    }

    /// Returns why nothing was logged, or nil once the carbs are in.
    private func logAndBolus(_ purchase: FoodPurchase, size: FoodPurchaseSize, grams: Double, shownUnits: Double, now: Date) async -> String? {
        guard let deviceManager, let loopManager = deviceManager.loopManager else {
            return "Loop was still starting. Open Loop to log it."
        }
        // If either can't be read, stop: it may already be covered
        let from = purchase.date.addingTimeInterval(-FoodPurchaseRules.coveredWindow)
        guard let carbs = try? await deviceManager.carbStore.getCarbEntries(start: from, end: now.addingTimeInterval(3600)),
              let doses = try? await deviceManager.doseStore.getDoses(start: from, end: now) else {
            return "Loop couldn't check your recent carbs and boluses. Open Loop to log it."
        }
        let manualBoluses = doses.filter { $0.type == .bolus && $0.automatic != true }.map(\.startDate)

        switch FoodPurchaseRules.answer(to: purchase, grams: grams, now: now, carbDates: carbs.map(\.startDate), bolusDates: manualBoluses) {
        case .invalidCarbs: return "Check the carb amounts in Loop's food purchase settings."
        case .tooLate: return "That purchase was over an hour ago. Open Loop to log what you ate and when."
        case .alreadyCovered: return "You already entered carbs or a bolus around then."
        case .log: break
        }

        // Worked out again now: glucose may have changed since the question was shown
        let newEntry = entry(grams: grams, size: size, date: purchase.date)
        let recommended = await recommendedBolus(for: newEntry)
        let units = deviceManager.roundBolusVolume(units: FoodPurchaseRules.unitsToGive(
            shown: shownUnits, recommendedNow: recommended, maximumBolus: loopManager.settings.maximumBolus))

        let stored: StoredCarbEntry? = await withCheckedContinuation { continuation in
            loopManager.addCarbEntry(newEntry) { result in
                switch result {
                case .success(let entry): continuation.resume(returning: entry)
                case .failure: continuation.resume(returning: nil)
                }
            }
        }
        guard let stored else { return "The carbs couldn't be saved. Open Loop to log them." }

        var decision = BolusDosingDecision(for: .normalBolus)
        decision.carbEntry = stored
        decision.manualBolusRequested = units
        loopManager.storeManualBolusDosingDecision(decision, withDate: now)

        guard units > 0 else {
            await tell("Logged \(Int(grams)) g, no bolus", "Loop doesn't recommend a bolus right now. If closed loop is on, it will keep adjusting.")
            return nil
        }
        do {
            try await deviceManager.enactBolus(units: units, activationType: .activationTypeFor(recommendedAmount: recommended, bolusAmount: units))
            await tell("Logged \(Int(grams)) g, bolusing \(Self.format(units)) U",
                       units < shownUnits - 0.001 ? "Less than the \(Self.format(shownUnits)) U shown, because Loop's recommendation changed." : "Open Loop to stop it.")
        } catch {
            log.error("Bolus for a purchase failed: %{public}@", String(describing: error))
            await tell("Logged \(Int(grams)) g, check the bolus", "The \(Self.format(units)) U bolus wasn't confirmed. Open Loop to see what was delivered before bolusing again.")
        }
        return nil
    }

    /// Loop's own recommendation for these carbs, rounded for the pump. Nil when Loop can't work one out.
    private func recommendedBolus(for entry: NewCarbEntry) async -> Double? {
        guard let deviceManager, let loopManager = deviceManager.loopManager else { return nil }
        let amount: Double? = await withCheckedContinuation { continuation in
            loopManager.getLoopState { _, state in
                let recommendation = try? state.recommendBolus(consideringPotentialCarbEntry: entry, replacingCarbEntry: nil,
                                                               considerPositiveVelocityAndRC: FeatureFlags.usePositiveMomentumAndRCForManualBoluses)
                continuation.resume(returning: recommendation?.amount)
            }
        }
        return amount.map { deviceManager.roundBolusVolume(units: $0) }
    }

    private func entry(grams: Double, size: FoodPurchaseSize, date: Date) -> NewCarbEntry {
        NewCarbEntry(quantity: HKQuantity(unit: .gram(), doubleValue: grams), startDate: date, foodType: size.foodType, absorptionTime: nil)
    }

    private static func format(_ units: Double) -> String {
        units.formatted(.number.precision(.fractionLength(0...2)))
    }

    private func tell(_ title: String, _ body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.notificationPrefix + ".result", content: content, trigger: nil))
    }
}

// MARK: - Shortcuts action

struct LogPurchaseIntent: AppIntent {
    static let title: LocalizedStringResource = "Tell Loop About a Food Purchase"
    static let description: IntentDescription? = IntentDescription("Lets Loop adjust a little after you buy food, and asks whether to log carbs and bolus. It only logs or boluses after you confirm.")
    static let openAppWhenRun = false

    @Parameter(title: "Merchant")
    var merchant: String?

    @Parameter(title: "Amount")
    var amount: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Tell Loop about \(\.$amount) at \(\.$merchant)")
    }

    func perform() async throws -> some IntentResult {
        await FoodPurchases.shared.receive(merchant: merchant, amountText: amount)
        return .result()
    }
}
