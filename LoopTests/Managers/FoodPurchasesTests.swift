//
//  FoodPurchasesTests.swift
//  LoopTests
//
//  What a food purchase may change by itself, and what one tap may log and bolus.
//

import XCTest
@testable import Loop

final class FoodPurchasesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let settings = FoodPurchaseSettings()

    private func purchase(_ size: FoodPurchaseSize = .coffeeAndFood, minutesAgo: Double = 1, amount: Double? = 12.4, place: String = "joe",
                          logged: FoodPurchaseSize? = nil, cancelled: Bool = false, lowest: Double? = nil) -> FoodPurchase {
        FoodPurchase(id: UUID().uuidString, placeKey: place, amount: amount, size: size, date: now.addingTimeInterval(-minutesAgo * 60),
                     cancelled: cancelled, loggedSize: logged, outcome: lowest.map { FoodPurchase.Outcome(rise: 60, lowest: $0) })
    }

    private func glucose(_ mgdl: Double, per5Min: Double = 0, minutesAgo: Double = 0) -> [AOGlucosePoint] {
        [AOGlucosePoint(date: now.addingTimeInterval(-(minutesAgo + 5) * 60), mgdl: mgdl - per5Min),
         AOGlucosePoint(date: now.addingTimeInterval(-minutesAgo * 60), mgdl: mgdl)]
    }

    func testOffUntilTurnedOn() {
        XCTAssertFalse(FoodPurchaseSettings().isEnabled)
    }

    func testAmounts() throws {
        XCTAssertEqual(try XCTUnwrap(FoodPurchaseRules.amount(from: "$12.40")), 12.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(FoodPurchaseRules.amount(from: "12,40 €")), 12.4, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(FoodPurchaseRules.amount(from: "$1,234.50")), 1234.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(FoodPurchaseRules.amount(from: "1,234")), 1234, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(FoodPurchaseRules.amount(from: "-$5.00")), -5, accuracy: 1e-9)
        for missing in [nil, "", "0.0", "$0.00", "abc"] as [String?] {
            XCTAssertNil(FoodPurchaseRules.amount(from: missing))
        }
    }

    func testGuessesThePlace() {
        XCTAssertEqual(FoodPurchaseRules.guessKind(merchantKey: FoodPurchaseRules.key(for: "Blue Bottle Coffee")), .coffeeShop)
        XCTAssertEqual(FoodPurchaseRules.guessKind(merchantKey: FoodPurchaseRules.key(for: "CAFÉ GRUMPY")), .coffeeShop)
        XCTAssertEqual(FoodPurchaseRules.guessKind(merchantKey: FoodPurchaseRules.key(for: "Joe's Pizza")), .restaurant)
    }

    func testSizeGoesByAmountThenByWhatWasLogged() {
        func size(_ amount: Double?, _ history: [FoodPurchase] = []) -> FoodPurchaseSize? {
            FoodPurchaseRules.size(kind: .coffeeShop, placeKey: "joe", amount: amount, settings: settings, history: history)
        }
        XCTAssertEqual(size(10), .coffee)
        XCTAssertEqual(size(10.01), .coffeeAndFood)
        XCTAssertEqual(size(nil), .coffee)
        XCTAssertEqual(size(12, Array(repeating: purchase(logged: .coffee), count: 2)), .coffeeAndFood)
        XCTAssertEqual(size(12, Array(repeating: purchase(logged: .coffee), count: 3)), .coffee)
        XCTAssertEqual(size(12, Array(repeating: purchase(amount: 4, logged: .coffee), count: 5)), .coffeeAndFood)
        XCTAssertEqual(size(12, Array(repeating: purchase(place: "other", logged: .coffee), count: 5)), .coffeeAndFood)
        XCTAssertNil(FoodPurchaseRules.size(kind: .ignored, placeKey: "joe", amount: 12, settings: settings, history: []))
    }

    func testPlanStaysWithinLimitsAndCoffeeKeepsTheTarget() {
        XCTAssertEqual(FoodPurchaseRules.plan(for: purchase(.coffee), settings: settings, history: []), FoodPurchaseRules.Plan(scale: 1.1, targetDrop: 0))
        XCTAssertEqual(FoodPurchaseRules.plan(for: purchase(), settings: settings, history: []), FoodPurchaseRules.Plan(scale: 1.2, targetDrop: 10))
        var extreme = settings
        extreme.coffeeAndFoodScale = 3
        extreme.targetDrop = 90
        XCTAssertEqual(FoodPurchaseRules.plan(for: purchase(), settings: extreme, history: []), FoodPurchaseRules.Plan(scale: 1.3, targetDrop: 20))
    }

    func testLowsAfterwardsMakeItDoLess() throws {
        func plan(lows: Int, logged: FoodPurchaseSize? = nil) -> FoodPurchaseRules.Plan? {
            let history = (0..<5).map { purchase(minutesAgo: Double(5 - $0) * 1440, logged: logged, lowest: $0 < lows ? 62 : 95) }
            return FoodPurchaseRules.plan(for: purchase(), settings: settings, history: history)
        }
        XCTAssertEqual(plan(lows: 1)?.scale, 1.2)
        let halved = try XCTUnwrap(plan(lows: 2))
        XCTAssertEqual(halved.scale, 1.1, accuracy: 1e-9)
        XCTAssertEqual(halved.targetDrop, 5, accuracy: 1e-9)
        XCTAssertNil(plan(lows: 3))
        // Lows after a logged bolus say nothing about the automatic part
        XCTAssertEqual(plan(lows: 5, logged: .coffeeAndFood)?.scale, 1.2)
    }

    func testWhatBlocksAnIncrease() {
        func blocked(_ g: [AOGlucosePoint], _ change: (inout FoodPurchaseRules.Conditions) -> Void = { _ in }) -> Bool {
            var c = FoodPurchaseRules.Conditions(now: now, glucose: g)
            change(&c)
            return FoodPurchaseRules.blocked(c) != nil
        }
        XCTAssertFalse(blocked(glucose(120)))
        XCTAssertFalse(blocked(glucose(100, per5Min: -4)))
        XCTAssertTrue(blocked(glucose(99)))
        XCTAssertTrue(blocked(glucose(140, per5Min: -5)))
        XCTAssertTrue(blocked(glucose(120, minutesAgo: 16)))
        XCTAssertTrue(blocked([]))
        XCTAssertTrue(blocked(glucose(120)) { $0.siteFailureSuspected = true })
        XCTAssertTrue(blocked(glucose(120)) { $0.needsLessInsulin = true })
        XCTAssertTrue(blocked(glucose(120)) { $0.highInsulinOnBoard = true })
        XCTAssertTrue(blocked(glucose(120)) { $0.alreadyCovered = true })
    }

    func testTargetNeverGoesBelow90() {
        XCTAssertEqual(FoodPurchaseRules.loweredTarget(105...115, drop: 10), 95...105)
        XCTAssertEqual(FoodPurchaseRules.loweredTarget(95...110, drop: 10), 90...105)
        XCTAssertNil(FoodPurchaseRules.loweredTarget(90...100, drop: 10))
        XCTAssertNil(FoodPurchaseRules.loweredTarget(87...95, drop: 10))
        XCTAssertNil(FoodPurchaseRules.loweredTarget(105...115, drop: 0))
    }

    func testOneTapOnlyLogsFreshUncoveredPurchases() {
        func answer(_ p: FoodPurchase, grams: Double = 40, carbs: [Double] = [], boluses: [Double] = []) -> FoodPurchaseRules.Answer {
            FoodPurchaseRules.answer(to: p, grams: grams, now: now, carbDates: carbs.map { now.addingTimeInterval(-$0 * 60) },
                                     bolusDates: boluses.map { now.addingTimeInterval(-$0 * 60) })
        }
        XCTAssertEqual(answer(purchase()), .log)
        XCTAssertEqual(answer(purchase(minutesAgo: 61)), .tooLate)
        XCTAssertEqual(answer(purchase(), carbs: [10]), .alreadyCovered)
        XCTAssertEqual(answer(purchase(), boluses: [10]), .alreadyCovered)
        XCTAssertEqual(answer(purchase(), carbs: [45], boluses: [45]), .log)
        XCTAssertEqual(answer(purchase(), grams: 0), .invalidCarbs)
        XCTAssertEqual(answer(purchase(), grams: 101), .invalidCarbs)
    }

    func testBolusIsNeverMoreThanShownOrRecommendedNow() {
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 3, recommendedNow: 4, maximumBolus: 10), 3)
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 3, recommendedNow: 1.5, maximumBolus: 10), 1.5)
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 3, recommendedNow: 4, maximumBolus: 2), 2)
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 0, recommendedNow: 4, maximumBolus: 10), 0)
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 3, recommendedNow: nil, maximumBolus: 10), 0)
        XCTAssertEqual(FoodPurchaseRules.unitsToGive(shown: 3, recommendedNow: 4, maximumBolus: nil), 0)
    }

    func testStopsUsingAPlaceAfterThreeDeclinesInARow() {
        let declined = purchase(cancelled: true)
        XCTAssertTrue(FoodPurchaseRules.shouldIgnore(placeKey: "joe", history: [purchase(), declined, declined, declined]))
        XCTAssertFalse(FoodPurchaseRules.shouldIgnore(placeKey: "joe", history: [declined, declined]))
        XCTAssertFalse(FoodPurchaseRules.shouldIgnore(placeKey: "joe", history: [declined, purchase(), declined, declined]))
    }

    func testOutcomeNeedsEnoughReadings() throws {
        let p = purchase(minutesAgo: 240)
        let readings = (-1...48).map { AOGlucosePoint(date: p.date.addingTimeInterval(Double($0) * 300), mgdl: $0 <= 0 ? 110 : ($0 == 12 ? 190 : 120)) }
        let outcome = try XCTUnwrap(FoodPurchaseRules.outcome(of: p, glucose: readings))
        XCTAssertEqual(outcome.rise, 80, accuracy: 1e-9)
        XCTAssertEqual(outcome.lowest, 120, accuracy: 1e-9)
        XCTAssertNil(FoodPurchaseRules.outcome(of: p, glucose: Array(readings.prefix(20))))
    }
}
