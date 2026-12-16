//
//  FoodPurchasesView.swift
//  Loop
//
//  Settings for what Loop does after an Apple Pay purchase at a coffee shop or restaurant.
//

import SwiftUI

@MainActor
struct FoodPurchasesView: View {
    @ObservedObject private var food = FoodPurchases.shared

    var body: some View {
        List {
            Section(footer: Text("After you buy food, Loop raises your insulin needs a little and may lower your target for a while. It also offers to log the carbs and bolus, which only happens if you confirm.")) {
                Toggle("Use food purchases", isOn: setting(\.isEnabled))
            }

            if let problem {
                Section { Text(problem).font(.subheadline) }
            }

            if let active = food.active() {
                Section(header: Text("Now")) {
                    Text("\(placeName(active.purchase.placeKey)): \(active.purchase.size.displayName), until \((active.purchase.date + food.state.settings.duration).formatted(date: .omitted, time: .shortened))")
                    Button("Not eating this", role: .destructive) { food.cancel(active.purchase.id) }
                }
            }

            Section(header: Text("Automatic adjustment"),
                    footer: Text("It waits if your glucose is under \(Int(FoodPurchaseRules.minimumGlucose)) or falling, after a recent workout, or with plenty of insulin on board. The target never goes below \(Int(FoodPurchaseRules.lowestTarget)) mg/dL. Your limits under Adapts to your day still apply.")) {
                percentRow("Coffee", \.coffeeScale)
                percentRow("Coffee and a pastry", \.coffeeAndFoodScale)
                percentRow("Restaurant meal", \.mealScale)
                Stepper(value: setting(\.targetDrop), in: FoodPurchaseRules.targetDropRange, step: 5) {
                    row("Lower target by", "\(Int(food.state.settings.targetDrop)) mg/dL")
                }
                Stepper(value: setting(\.duration), in: FoodPurchaseRules.durationRange, step: 1800) {
                    row("For", "\((food.state.settings.duration / 3600).formatted()) h")
                }
            }

            Section(header: Text("When you confirm"),
                    footer: Text("Carbs to log, with the bolus Loop recommends for them. These are starting points, so set them to match what you usually order. If your settings already make up for food you don't log, start low.")) {
                gramsRow("Coffee", \.coffeeGrams)
                gramsRow("Coffee and a pastry", \.coffeeAndFoodGrams)
                gramsRow("Restaurant meal", \.mealGrams)
            }

            Section(footer: Text("Above this at a coffee shop, Loop expects a pastry too. After you've logged three like it at a place, it goes by what you usually pick there.")) {
                Stepper(value: setting(\.foodThreshold), in: 1...50, step: 1) {
                    row("Pastry if over", food.state.settings.foodThreshold.formatted(.currency(code: Locale.current.currency?.identifier ?? "USD").precision(.fractionLength(0))))
                }
            }

            Section(header: Text("Set up in Shortcuts"),
                    footer: Text("This works when you pay in person with Apple Pay. Online and delivery orders usually don't trigger it.")) {
                Text("1. Open Shortcuts, tap Automation, then +. Choose Wallet (or Transaction).")
                Text("2. Pick your cards and the food and drink category. Choose Run Immediately.")
                Text("3. Add Loop's action Tell Loop About a Food Purchase.")
                Text("4. Set Amount and Merchant to Shortcut Input, then pick Amount and Merchant from it.")
            }
            .font(.subheadline)

            if !places.isEmpty {
                Section(header: Text("Places"), footer: Text("Loop stops using a place after you answer Not eating this three times in a row.")) {
                    ForEach(places, id: \.key) { place in
                        Picker(selection: Binding(get: { place.value.kind }, set: { food.setKind($0, forPlace: place.key) })) {
                            Text("Coffee shop").tag(FoodPlaceKind.coffeeShop)
                            Text("Restaurant").tag(FoodPlaceKind.restaurant)
                            Text("Don't use").tag(FoodPlaceKind.ignored)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(place.value.name)
                                if let history = history(place.key) {
                                    Text(history).font(.footnote).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .insetGroupedListStyle()
        .navigationTitle("Food Purchases")
    }

    /// The automatic part runs through the adaptive layer
    private var problem: String? {
        guard food.state.settings.isEnabled else { return nil }
        guard let config = AdaptiveOverrideManager.shared?.config, config.enabled else {
            return "Adapts to your day is off, so there's no automatic adjustment. You'll still be asked about purchases."
        }
        return config.mode == .suggest ? "Adapts to your day only suggests changes right now. Set it to automatic for purchases to adjust insulin." : nil
    }

    private var places: [(key: String, value: FoodPlace)] {
        food.state.places.sorted { $0.value.lastSeen > $1.value.lastSeen }
    }

    private func placeName(_ key: String) -> String { food.state.places[key]?.name ?? key }

    private func history(_ key: String) -> String? {
        let rises = food.state.purchases.filter { $0.placeKey == key && !$0.cancelled }.compactMap { $0.outcome?.rise }
        guard !rises.isEmpty else { return nil }
        let average = Int((rises.reduce(0, +) / Double(rises.count)).rounded())
        return "Average rise \(average) mg/dL, \(rises.count) \(rises.count == 1 ? "visit" : "visits")"
    }

    private func setting<Value>(_ keyPath: WritableKeyPath<FoodPurchaseSettings, Value>) -> Binding<Value> {
        Binding(get: { food.state.settings[keyPath: keyPath] },
                set: { newValue in food.updateSettings { $0[keyPath: keyPath] = newValue } })
    }

    private func percentRow(_ title: String, _ keyPath: WritableKeyPath<FoodPurchaseSettings, Double>) -> some View {
        Stepper(value: setting(keyPath), in: FoodPurchaseRules.scaleRange, step: 0.05) {
            row(title, AODecisionEngine.percent(food.state.settings[keyPath: keyPath]))
        }
    }

    private func gramsRow(_ title: String, _ keyPath: WritableKeyPath<FoodPurchaseSettings, Double>) -> some View {
        Stepper(value: setting(keyPath), in: FoodPurchaseRules.gramsRange, step: 1) {
            row(title, "\(Int(food.state.settings[keyPath: keyPath])) g")
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary).monospacedDigit()
        }
    }
}
