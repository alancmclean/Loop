//
//  AOOutlookTests.swift
//  LoopTests
//
//  Proactive suggestions: when Claude is asked (and when the cached cards are kept), what it is told,
//  and what its answers are allowed to do.
//

import XCTest
@testable import Loop

final class AOOutlookTests: XCTestCase {

    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    /// Monday 2026-12-28 at `hour` (UTC).
    private func at(_ hour: Double, day: Int = 28) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: day))!.addingTimeInterval(hour * 3600)
    }

    private func event(_ id: String, _ title: String, _ start: Double, _ end: Double, day: Int = 28) -> AOUpcomingEvent {
        AOUpcomingEvent(id: id, title: title, location: nil, start: at(start, day: day), end: at(end, day: day), allDay: false)
    }

    private func input(_ hour: Double, day: Int = 28, events: [AOUpcomingEvent] = []) -> AOOutlookInput {
        var i = AOOutlookInput(now: at(hour, day: day), calendar: utc)
        i.events = events
        return i
    }

    private func card(_ key: String = "ride-2026-12-28", topic: AOAheadCard.Topic = .exercise, start: Double = 16, end: Double = 18, scale: Double = 0.7,
                      status: AOAheadCard.Status = .new, kind: AOAheadCard.Kind = .adjust, event: Double = 17.5) -> AOAheadCard {
        AOAheadCard(id: "id-" + key, key: key, kind: kind, topic: topic, title: "Ease off", why: "Ride ahead.", event: "Ride home", eventStart: at(event), eventEnd: nil,
                     start: at(start), end: at(end), scale: scale, confidence: .high, evidence: [], createdAt: at(12), status: status)
    }

    // MARK: When to ask (the cache)

    private func decide(_ last: AOOutlookRun?, _ i: AOOutlookInput, looks: Int = 2, tokens: Int = 0, budget: AOOutlookBudget = .standard, manual: Bool = false) -> AOOutlookPolicy.Decision {
        AOOutlookPolicy.decide(last: last, current: AOOutlookFingerprint(i), now: i.now, calendar: utc, looksToday: looks, tokensToday: tokens, budget: budget, manual: manual)
    }

    private func isLook(_ d: AOOutlookPolicy.Decision) -> Bool { if case .look = d { return true } else { return false } }

    func testNothingNewKeepsTheCachedCards() {
        let meeting = event("m", "Design review", 20, 21)
        let first = input(14.2, events: [meeting])
        XCTAssertEqual(decide(nil, first), .look(because: "first look"))
        let run = AOOutlookRun(date: first.now, fingerprint: AOOutlookFingerprint(first))
        // Every 5 minutes for the next hours: same facts, no call.
        for minutes in stride(from: 5.0, through: 160, by: 5) {
            XCTAssertEqual(decide(run, input(14.2 + minutes / 60, events: [meeting])), .cached(because: "nothing new"), "\(minutes) min")
        }
        // 3 hours before the meeting it's worth one more look.
        XCTAssertEqual(decide(run, input(17.1, events: [meeting])), .look(because: "soon:m"))
    }

    func testNewsIsLookedAtButNotTooOften() {
        let run = AOOutlookRun(date: at(14.1), fingerprint: AOOutlookFingerprint(input(14.1)))
        let dinner = [event("d", "Dinner with Sam", 19.5, 21)]
        XCTAssertFalse(isLook(decide(run, input(14.2, events: dinner))))           // 6 minutes later: wait
        XCTAssertTrue(isLook(decide(run, input(14.5, events: dinner))))            // 24 minutes later: look
        var moved = input(14.5)
        moved.place = AOPlaceNow(label: "Work", since: nil)
        XCTAssertEqual(decide(run, moved), .look(because: "place:Work"))
        // Small changes wait two hours; an event that's over isn't news.
        var glucose = input(15)
        glucose.body.glucose = 230
        XCTAssertFalse(isLook(decide(run, glucose)))
        glucose.now = at(16.2)
        XCTAssertEqual(decide(run, glucose), .look(because: "glucose:high"))
        let after = AOOutlookRun(date: at(14.1), fingerprint: AOOutlookFingerprint(input(14.1, events: [event("x", "Call", 14, 14.5)])))
        XCTAssertFalse(isLook(decide(after, input(15))))
    }

    func testTomorrowsUsualMeetingsArentNewsUntilEvening() {
        let tomorrow = event("t", "Standup", 9, 9.5, day: 29)
        XCTAssertFalse(AOOutlookFingerprint(input(12, events: [tomorrow])).strong.contains { $0.hasPrefix("event:") })
        XCTAssertTrue(AOOutlookFingerprint(input(18.5, events: [tomorrow])).strong.contains { $0.hasPrefix("event:t") })
    }

    func testBudgetNightAndFailures() {
        let run = AOOutlookRun(date: at(14.1), fingerprint: AOOutlookFingerprint(input(14.1)))
        let news = input(15, events: [event("d", "Dinner", 19, 21)])
        XCTAssertEqual(decide(run, news, looks: 18), .cached(because: "today's looks are used up"))
        XCTAssertEqual(decide(run, news, tokens: 120_000), .cached(because: "today's tokens are used up"))
        XCTAssertTrue(isLook(decide(run, news, looks: 18, budget: .generous)))
        XCTAssertTrue(isLook(decide(run, news, looks: 99, manual: true)))
        XCTAssertEqual(decide(run, input(3, day: 29, events: [event("d", "Flight", 6, 9, day: 29)])), .cached(because: "night"))
        // After two failures in a row it waits 30 minutes from the last try.
        var failing = run
        failing.failures = 2
        failing.lastAttempt = at(14.9)
        XCTAssertEqual(decide(failing, news), .cached(because: "waiting to try again"))
        failing.lastAttempt = at(14.4)
        XCTAssertTrue(isLook(decide(failing, news)))
    }

    func testAnOrdinaryDayStaysWellUnderTheBudget() {
        // Ticks every 5 minutes from 05:00 to 23:00: commute, five meetings, lunch out, steps and glucose moving about.
        let meetings = [event("1", "Standup", 9.5, 9.75), event("2", "Review", 11, 12), event("3", "1:1", 14, 14.5), event("4", "Workshop", 15, 17), event("5", "Dinner", 19.5, 21)]
        var run: AOOutlookRun?
        var looks = 0
        for step in 0..<(18 * 12) {
            let hour = 5 + Double(step) / 12
            var i = input(hour, events: meetings)
            i.place = AOPlaceNow(label: hour < 8.3 || hour > 18.3 ? "Home" : hour > 8.8 && hour < 17.8 ? (hour > 12.2 && hour < 13 ? "Café" : "Work") : "out", since: nil)
            i.activity.moving = (hour > 8.3 && hour < 8.8) || (hour > 17.8 && hour < 18.3) ? "cycling" : nil
            i.activity.ridesToday = hour > 18.3 ? [DateInterval(start: at(8.3), end: at(8.8)), DateInterval(start: at(17.8), end: at(18.3))] : hour > 8.8 ? [DateInterval(start: at(8.3), end: at(8.8))] : []
            i.activity.stepsToday = Int((hour - 5) * 700)
            i.body.glucose = 130 + 90 * sin(hour * 1.3)
            if case .look = decide(run, i, looks: looks, tokens: looks * 4500) {
                looks += 1
                run = AOOutlookRun(date: i.now, fingerprint: AOOutlookFingerprint(i), lastAttempt: i.now)
            }
        }
        XCTAssertGreaterThanOrEqual(looks, 8)
        XCTAssertLessThanOrEqual(looks, 18)
    }

    // MARK: Tokens

    func testLedgerAddsUpUsageAndCost() throws {
        let reply = Data(#"{"content":[],"usage":{"input_tokens":2000,"output_tokens":1000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}"#.utf8)
        let haiku = try XCTUnwrap(AOTokenLedger.usage(from: reply, model: "claude-haiku-5-5"))
        let sonnet = try XCTUnwrap(AOTokenLedger.usage(from: reply, model: "claude-sonnet-5-5"))
        XCTAssertEqual(haiku.cost, 0.0007, accuracy: 1e-9)
        XCTAssertEqual(sonnet.cost, 0.014, accuracy: 1e-9)
        var l = AOTokenLedger()
        l.add(haiku, purpose: .suggestions, at: at(10), calendar: utc)
        l.add(haiku, purpose: .suggestions, at: at(11), calendar: utc)
        l.add(sonnet, purpose: .chat, at: at(11), calendar: utc)
        XCTAssertEqual(l.usage([.suggestions], on: at(12), calendar: utc).calls, 2)
        XCTAssertEqual(l.usage([.suggestions, .habits], on: at(12), calendar: utc).tokens, 6000)
        XCTAssertEqual(l.usage(on: at(12, day: 29), calendar: utc).calls, 0)
        XCTAssertEqual(try XCTUnwrap(l.averageCost(before: at(1, day: 29), calendar: utc)), 0.0154, accuracy: 1e-9)
        XCTAssertNil(AOTokenLedger.usage(from: Data("{}".utf8), model: "m"))
    }

    // MARK: Email

    func testOnlyPlansAreReadAndSecretsNeverAre() {
        XCTAssertTrue(AOMailFilter.isPlan(subject: "Your reservation at Lilia is confirmed", snippet: "Tue 7:30 PM, table for 2"))
        XCTAssertTrue(AOMailFilter.isPlan(subject: "Trip to SFO", snippet: "Your flight UA 512 departs"))
        XCTAssertFalse(AOMailFilter.isPlan(subject: "Your verification code", snippet: "Use 482913 to confirm your booking"))
        XCTAssertFalse(AOMailFilter.isPlan(subject: "Your statement is ready", snippet: "Ticket to savings"))
        XCTAssertFalse(AOMailFilter.isPlan(subject: "Quarterly numbers", snippet: "See attached"))
        XCTAssertEqual(AOMailFilter.clean("It&#39;s on &amp; set  https://x.co/abc?d=1 card 4111 1111 1111 1111 at 7:30"), "It's on & set card … at 7:30")
        let many = (0..<20).map { AOMailHint(id: "\($0)", from: "Resy", subject: "Reservation", snippet: "", date: at(Double($0) / 2)) }
        XCTAssertEqual(AOMailFilter.hints(many, now: at(12)).count, AOMailFilter.maxSent)
    }

    // MARK: Places

    func testHomeAndWorkAreLearnedFromWhenYoureThere() {
        var visits: [AOVisit] = []
        for day in 21...25 {   // Monday to Friday
            visits.append(AOVisit(latitude: 40.700, longitude: -73.950, arrival: at(-5, day: day), departure: at(8, day: day)))
            visits.append(AOVisit(latitude: 40.750, longitude: -73.990, arrival: at(8.7, day: day), departure: at(17.5, day: day)))
        }
        visits.append(AOVisit(latitude: 40.72, longitude: -73.96, arrival: at(18, day: 25), departure: at(19, day: 25)))
        let places = AOPlaceLearner.places(visits, known: [], now: at(12), calendar: utc)
        XCTAssertEqual(places.map(\.name), ["Home", "Work", nil])
        XCTAssertEqual(AOPlaceLearner.now(places: places, latitude: 40.7501, longitude: -73.9901, visit: nil).label, "Work")
        let out = AOPlaceLearner.now(places: places, latitude: 40.77, longitude: -73.99, visit: nil)
        XCTAssertEqual(out.label, "out")
        XCTAssertEqual(out.detail, "about 2 km from Work")
    }

    // MARK: The request

    func testPromptIsASummaryWithoutCoordinates() throws {
        var i = input(15, events: [event("d", "Dinner with Sam", 19.5, 21)])
        i.place = AOPlaceNow(label: "Work", since: at(8.8))
        i.mail = [AOMailHint(id: "1", from: "Resy", subject: "Reservation confirmed", snippet: "Lilia, 7:30 PM", date: at(9))]
        i.activity = AOActivityNow(stepsToday: 4200, stepsLastHour: 100, moving: nil, ridesToday: [DateInterval(start: at(8.3), end: at(8.8))])
        i.body.glucose = 142
        i.habitFacts = ["Rides home around 17:45 on office days"]
        i.suggestions = [card(), card("lunch-2026-12-28", topic: .meal, status: .dismissed, event: 12.5)]
        i.missing = ["location"]
        let text = AOOutlookPrompt.user(i)
        for expected in ["Now: 2026-12-28 15:00, Monday", "2026-12-28 19:30–21:00 Dinner with Sam", "Resy: Reservation confirmed", "Now: Work since Mon 08:48",
                         "rode or ran Mon 08:18–08:48", "4200 steps today", "142; insulin needs now 100%", "Rides home around 17:45", "ride-2026-12-28: Ease off, 70%",
                         "Dismissed (don't repeat): lunch-2026-12-28", "Not connected (unknown, not empty): location."] {
            XCTAssertTrue(text.contains(expected), "missing “\(expected)” in:\n\(text)")
        }
        XCTAssertLessThan(text.count, 2500)

        let body = try XCTUnwrap(AOOutlookPrompt.requestBody(model: "claude-haiku-5-5", input: i))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let output = try XCTUnwrap(json["output_config"] as? [String: Any])
        XCTAssertEqual((output["format"] as? [String: Any])?["type"] as? String, "json_schema")
        XCTAssertNil(json["tool_choice"])   // refused by current models
        XCTAssertGreaterThanOrEqual(json["max_tokens"] as? Int ?? 0, 4000)   // reasoning counts toward it
    }

    /// The API refuses these keywords, and objects that aren't closed.
    func testSchemasOnlyUseWhatTheAPIAccepts() {
        func check(_ value: Any, _ path: String) {
            if let o = value as? [String: Any] {
                for key in ["minimum", "maximum", "multipleOf", "maxItems", "minItems"] where o[key] is Int { XCTFail("\(path).\(key)") }
                if o["type"] as? String == "object" {
                    XCTAssertEqual(o["additionalProperties"] as? Bool, false, path)
                    XCTAssertEqual(Set(o["required"] as? [String] ?? []), Set((o["properties"] as? [String: Any] ?? [:]).keys), path)
                }
                for (k, v) in o { check(v, path + "." + k) }
            }
        }
        check(AOOutlookPrompt.schema, "suggestions")
        check(AOHabitStudy.schema, "habits")
    }

    // MARK: Checking answers

    private func raw(_ change: [String: Any] = [:]) -> [String: Any] {
        var o: [String: Any] = [
            "key": "ride-home-2026-12-28", "kind": "adjust", "topic": "exercise", "title": "Ease off before your ride", "why": "You usually ride home around 17:45.",
            "event": "Ride home", "event_start": "2026-12-28 17:45", "event_end": "2026-12-28 18:15", "start": "2026-12-28 16:30", "minutes": 105, "percent": 70,
            "confidence": "high", "evidence": [["source": "habit", "text": "Rides home on office days"]] as [[String: Any]],
        ]
        for (k, v) in change { o[k] = v }
        return o
    }

    private func parse(_ cards: [[String: Any]], now: Double = 15, range: ClosedRange<Double> = 0.5...1.5, again: String = "") -> (cards: [AOAheadCard], lookAgain: Date?) {
        AOOutlookParser.cards(["suggestions": cards, "look_again_at": again], now: at(now), calendar: utc, range: range)
    }

    func testAGoodCardIsKept() throws {
        let answer = parse([raw()], again: "2026-12-28 18:30")
        let c = try XCTUnwrap(answer.cards.first)
        XCTAssertEqual(c.scale, 0.7)
        XCTAssertEqual(c.start, at(16.5))
        XCTAssertEqual(c.end, at(18.25))
        XCTAssertEqual(c.eventEnd, at(18.25))
        XCTAssertEqual(answer.lookAgain, at(18.5))
    }

    func testCardsCantGoPastTheLimits() {
        XCTAssertEqual(parse([raw(["percent": 20])]).cards.first?.scale, 0.5)                                             // never under 50%
        XCTAssertEqual(parse([raw(["percent": 60])], range: 0.8...1.2).cards.first?.scale, 0.8)                         // your lowest
        XCTAssertEqual(parse([raw(["percent": 190, "topic": "stress"])], range: 0.1...2).cards.first?.scale, 1.2)       // never over 120%
        XCTAssertTrue(parse([raw(["percent": 120])]).cards.isEmpty)                                                      // more insulin for a ride
        XCTAssertTrue(parse([raw(["percent": 110, "topic": "alcohol"])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["percent": 110, "topic": "sleep"])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["percent": 98])]).cards.isEmpty)                                                       // nothing to change
        XCTAssertEqual(parse([raw(["minutes": 2000])]).cards.first.map { $0.end.timeIntervalSince($0.start) }, AOAssistantPlan.maxDuration)
    }

    func testCardsThatShouldntBeShown() {
        XCTAssertTrue(parse([raw(["why": "Take 2.5 units before you go."])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["title": "Eat 20 g now"])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["evidence": [[String: Any]]()])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["start": "soon"])]).cards.isEmpty)
        XCTAssertTrue(parse([raw(["start": "2026-12-31 16:30", "event_start": "2026-12-31 17:45"])]).cards.isEmpty)
        XCTAssertTrue(parse([raw()], now: 18).cards.isEmpty)   // most of the window is gone
        XCTAssertTrue(AOOutlookParser.namesAnAmount("bolus 3U"))
        XCTAssertFalse(AOOutlookParser.namesAnAmount("Dinner for 10 guests at 7, about 60 minutes before"))
    }

    func testOverlappingChangesKeepTheSurerOne() {
        let cards = parse([raw(["confidence": "low", "key": "a", "topic": "stress", "percent": 110, "start": "2026-12-28 16:00"]), raw(["key": "b"]),
                           raw(["key": "c", "kind": "reminder", "topic": "meal", "start": "2026-12-28 17:00", "event_start": "2026-12-28 19:30", "percent": 100])]).cards
        XCTAssertEqual(cards.map(\.key), ["b", "c"])
    }

    func testANewLookUpdatesCardsAndRespectsAnswers() {
        let open = card("ride", start: 16.5), gone = card("lunch", topic: .meal, start: 15.5, end: 17, event: 16.5)
        let refused = card("coffee", topic: .routine, start: 17, end: 19, status: .dismissed, event: 18), planned = card("flight", topic: .travel, start: 19, end: 22, status: .accepted, event: 20)
        // Same ride under another name, 15 minutes later; coffee comes back; a new dinner.
        let fresh = [card("bike-home", start: 16.75, scale: 0.65, event: 17.75), card("coffee-again", topic: .routine, start: 17.2, end: 19, event: 18.2),
                     card("dinner", topic: .meal, start: 18.5, end: 20, scale: 0.9, event: 19.5)]
        let merged = AOOutlookParser.merge(fresh, into: [open, gone, refused, planned], now: at(15))
        XCTAssertEqual(merged.map(\.id), ["id-ride", "id-coffee", "id-dinner", "id-flight"])
        XCTAssertEqual(merged[0].scale, 0.65)              // updated in place, same id (its notification is replaced)
        XCTAssertEqual(merged[1].status, .dismissed)       // still dismissed
        XCTAssertEqual(merged[3].status, .accepted)
    }

    func testATapLateOnlyPlansWhatsLeft() {
        let c = card(start: 16, end: 18)
        XCTAssertEqual(c.plan(at: at(15)), .plan(scale: 0.7, start: at(16), end: at(18), reason: "Ease off"))
        XCTAssertEqual(c.plan(at: at(16.5)), .plan(scale: 0.7, start: at(16.5), end: at(18), reason: "Ease off"))
        XCTAssertNil(c.plan(at: at(17.7)))
        XCTAssertNil(card(status: .dismissed).plan(at: at(15)))
        XCTAssertNil(card(kind: .reminder).plan(at: at(15)))
    }

    func testRepliesWithReasoningErrorsAndCutOffs() throws {
        let good = Data(#"{"stop_reason":"end_turn","content":[{"type":"thinking","thinking":"","signature":"x"},{"type":"text","text":"{\"suggestions\":[],\"look_again_at\":\"\"}"}]}"#.utf8)
        XCTAssertNotNil(try AOOutlookPrompt.object(from: good).get()["suggestions"])
        func message(_ s: String) -> String? { if case .failure(let e) = AOOutlookPrompt.object(from: Data(s.utf8)) { return e.message } else { return nil } }
        XCTAssertEqual(message(#"{"type":"error","error":{"message":"invalid x-api-key"}}"#), "invalid x-api-key")
        XCTAssertEqual(message(#"{"stop_reason":"max_tokens","content":[{"type":"thinking","thinking":""}]}"#), "The answer was cut off")
    }

    // MARK: Habits and feedback

    func testFeedbackAndEpisodes() throws {
        XCTAssertNil(AOOutlookFeedback.summary([card(status: .accepted)]))
        var done = card("a", status: .accepted)
        done.outcome = AOOutlookFeedback.outcome([84, 90, 120, 150, 170, 190])
        let text = try XCTUnwrap(AOOutlookFeedback.summary([done, card("b", status: .dismissed), card("c", status: .accepted)]))
        XCTAssertTrue(text.contains("exercise: accepted 2 of 3"))
        XCTAssertTrue(text.contains("exercise 70%: 84–190"))
        XCTAssertNil(AOOutlookFeedback.outcome([100, 110]))

        // 5-minute readings: a 20-minute low at 03:00 and a 90-minute high at 13:00.
        let g = (0..<288).map { i -> AOGlucosePoint in
            let hour = Double(i) / 12
            return AOGlucosePoint(date: at(hour), mgdl: hour >= 3 && hour <= 3.34 ? 61 : hour >= 13 && hour < 14.51 ? 244 : 120)
        }
        XCTAssertEqual(AOHabitStudy.episodes(g, calendar: utc), ["Lows: Mon 12-28 03:00 (61, 20 min)", "Highs over 200: Mon 12-28 13:00 (peak 244, 90 min)"])
        XCTAssertEqual(AOHabitStudy.episodes([], calendar: utc), [])
        XCTAssertTrue(AOHabitStudy.isDue(nil, lastTry: nil, now: at(12)))
        XCTAssertFalse(AOHabitStudy.isDue(AOHabitStudy(date: at(12, day: 26), facts: []), lastTry: nil, now: at(12)))
        XCTAssertTrue(AOHabitStudy.isDue(AOHabitStudy(date: at(12, day: 25), facts: []), lastTry: nil, now: at(12)))
    }

    func testDecisionsLeaveRoomForReasoning() throws {
        let body = try XCTUnwrap(AOClaude.requestBody(model: "claude-sonnet-5-5", user: "hi"))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertGreaterThanOrEqual(json["max_tokens"] as? Int ?? 0, 2000)
        XCTAssertEqual((json["output_config"] as? [String: Any])?["effort"] as? String, "medium")
        let cut = Data(#"{"stop_reason":"max_tokens","content":[{"type":"thinking","thinking":""}]}"#.utf8)
        XCTAssertEqual(AOClaude.replyText(cut).error, "Ran out of room before answering")
    }

    func testSuggestionsSleepAtNightUnlessYoureOut() {
        let run = AOOutlookRun(date: at(21), fingerprint: AOOutlookFingerprint(input(21)))
        XCTAssertEqual(decide(run, input(23.5, events: [event("f", "Flight", 9, 11, day: 29)])), .cached(because: "night"))
        XCTAssertEqual(decide(run, input(2, day: 29)), .cached(because: "night"))
        var out = input(23.5)
        out.place = AOPlaceNow(label: "Bar Goto (bar)", since: nil)
        XCTAssertEqual(decide(run, out), .look(because: "place:Bar Goto (bar)"))
    }

    // MARK: Claude mode: when it's asked

    private func moment(_ hour: Double, _ glucose: Double, rate: Double = 0, course: [Double]? = nil, day: Int = 28, asleep: Bool = false,
                        bolus: Double? = nil, signals: Set<String> = [], iob: Double = 1) -> AOClaudeMoment {
        AOClaudeMoment(date: at(hour, day: day), glucose: glucose, perMinute: rate, course: course ?? Array(repeating: glucose, count: 13), insulinRatio: iob,
                       lastManualBolus: bolus.map { at($0) }, signals: signals, asleep: asleep)
    }

    private func answer(_ scale: Double, at hour: Double, hold minutes: Double? = nil, day: Int = 28) -> AOClaude.Answer {
        AOClaude.Answer(scale: scale, reason: "r", model: "m", askedAt: at(hour, day: day), glucoseDate: at(hour, day: day), hold: minutes.map { $0 * 60 })
    }

    func testClaudeIsntAskedWhenAllIsSteady() {
        XCTAssertEqual(AOClaudePacer.step(moment(14, 118), answer: nil, state: .init()), .steady)
        XCTAssertEqual(AOClaudePacer.step(moment(3, 160, asleep: true), answer: nil, state: .init(lastAsk: at(-4))), .steady)
        // The same high counts by day, not in the night; a higher one counts then too.
        XCTAssertEqual(AOClaudePacer.step(moment(14, 180), answer: nil, state: .init()), .ask("glucose is high"))
        XCTAssertEqual(AOClaudePacer.step(moment(3, 180, asleep: true), answer: nil, state: .init()), .steady)
        XCTAssertEqual(AOClaudePacer.step(moment(3, 200, asleep: true), answer: nil, state: .init()), .ask("glucose is high"))
        XCTAssertEqual(AOClaudePacer.step(moment(3, 100, course: [100, 85, 66], asleep: true), answer: nil, state: .init()), .ask("heading low"))
        XCTAssertEqual(AOClaudePacer.step(moment(14, 140, rate: -2.4), answer: nil, state: .init()), .ask("falling fast"))
    }

    func testAnAnswerStandsUntilItsTimeOrASurprise() {
        let asked = moment(14, 190, course: [190, 186, 180, 172, 165, 158, 150])
        let state = AOClaudePacer.State(lastAsk: at(14), failures: 0, moment: asked)
        let held = answer(1.1, at: 14, hold: 40)
        // As forecast: nothing to ask at any reading in between.
        for (minutes, g) in [(5.0, 189.0), (15, 187), (25, 183), (35, 176)] {
            XCTAssertEqual(AOClaudePacer.step(moment(14 + minutes / 60, g), answer: held, state: state), .hold, "\(minutes)")
        }
        XCTAssertEqual(AOClaudePacer.step(moment(14.7, 172), answer: held, state: state), .ask("checking whether 110% is still right"))
        XCTAssertEqual(AOClaudePacer.step(moment(14.35, 222), answer: held, state: state), .ask("higher than Loop expected"))
        XCTAssertEqual(AOClaudePacer.step(moment(14.35, 180, rate: -1.6), answer: held, state: state), .ask("coming down on more insulin"))
        XCTAssertEqual(AOClaudePacer.step(moment(14.35, 183, bolus: 14.2), answer: held, state: state), .ask("a new bolus"))
        XCTAssertEqual(AOClaudePacer.step(moment(14.35, 183, signals: ["Recent exercise"]), answer: held, state: state), .ask("recent exercise"))
        // Too soon after asking, even with a reason; back in range, an increase just ends.
        XCTAssertEqual(AOClaudePacer.step(moment(14.1, 225), answer: held, state: state), .hold)
        XCTAssertEqual(AOClaudePacer.step(moment(14.6, 112, rate: -0.5, course: [112]), answer: held, state: .init(lastAsk: at(14))), .steady)
    }

    func testHoldsAreBounded() {
        XCTAssertEqual(AOClaudePacer.hold(answer(1.1, at: 1, hold: 300)), 45 * 60)
        XCTAssertEqual(AOClaudePacer.hold(answer(0.8, at: 1, hold: 300)), 75 * 60)
        XCTAssertEqual(AOClaudePacer.hold(answer(0.3, at: 1, hold: 300)), 30 * 60)
        XCTAssertEqual(AOClaudePacer.hold(answer(1, at: 1, hold: 300)), 120 * 60)
        XCTAssertEqual(AOClaudePacer.hold(answer(1, at: 1, hold: 1)), 15 * 60)
        XCTAssertEqual(AOClaudePacer.hold(answer(1, at: 1)), 30 * 60)
        let parsed = AOClaude.parse(#"{"scale": 0.9, "reason": "x", "hold_minutes": 50}"#, range: 0.8...1.2)
        XCTAssertEqual(parsed?.hold, 3000)
        XCTAssertNil(AOClaude.parse(#"{"scale": 0.9, "reason": "x"}"#, range: 0.8...1.2)?.hold ?? nil)
    }

    func testWhenClaudeCantBeReached() {
        let state = AOClaudePacer.State(lastAsk: at(14.75), failures: 1, moment: moment(14.75, 190))
        // The increase's time is up and the retry has to wait: kept briefly, then dropped.
        XCTAssertEqual(AOClaudePacer.step(moment(14.9, 190), answer: answer(1.1, at: 14, hold: 45), state: state), .hold)
        XCTAssertEqual(AOClaudePacer.step(moment(15.02, 190), answer: answer(1.1, at: 14, hold: 45), state: state), .wait)
        XCTAssertEqual(AOClaudePacer.step(moment(15.3, 190), answer: nil, state: state), .ask("glucose is high"))
    }

    func testAsleepNeedsTheHourAndStillness() {
        XCTAssertTrue(AOClaudeMoment.isAsleep(at(2), stepsLastHour: 0, calendar: utc))
        XCTAssertTrue(AOClaudeMoment.isAsleep(at(23.2), stepsLastHour: nil, calendar: utc))
        XCTAssertFalse(AOClaudeMoment.isAsleep(at(23.2), stepsLastHour: 900, calendar: utc))
        XCTAssertFalse(AOClaudeMoment.isAsleep(at(7), stepsLastHour: 0, calendar: utc))
    }

    /// A full day of readings: a quiet night, three meals with spikes, an afternoon ride. It was 288 calls.
    func testADayTakesAFewDozenCallsAndAQuietNightNone() {
        func glucose(_ h: Double) -> Double {
            func bump(_ c: Double, _ height: Double, _ w: Double) -> Double { height * exp(-pow((h - c) / w, 2)) }
            return 112 + bump(9, 95, 0.9) + bump(13.3, 70, 0.8) + bump(20.3, 110, 1.1) - bump(18, 30, 0.7) + 5 * sin(h * 2)
        }
        var state = AOClaudePacer.State(), cached: AOClaude.Answer?, night = 0, day = 0
        for i in 0..<288 {
            let h = Double(i) / 12, g = glucose(h)
            // Loop's forecast knows part of what's coming.
            let course = (0...12).map { k in g + 0.6 * (glucose(h + Double(k) / 4) - g) }
            var m = moment(h, g, rate: (g - glucose(h - 0.25)) / 15, course: course, asleep: h < 6.5 || h >= 23)
            m.lastManualBolus = [20, 13, 8.7].first { $0 <= h }.map { at($0) }
            m.signals = h >= 17.7 && h < 20.7 ? ["Recent exercise"] : []
            switch AOClaudePacer.step(m, answer: cached, state: state) {
            case .ask:
                if m.asleep { night += 1 } else { day += 1 }
                state = .init(lastAsk: m.date, failures: 0, moment: m)
                cached = answer(g > 175 ? 1.1 : g < 95 ? 0.85 : 1, at: h, hold: 30)
            case .steady: cached = nil
            case .hold, .wait: break
            }
        }
        XCTAssertEqual(night, 0)
        XCTAssertGreaterThanOrEqual(day, 8)
        XCTAssertLessThanOrEqual(day, 32)
        print("calls in a day:", day)
    }

    // MARK: Outings

    private func outing(_ id: String, _ kind: AOOutingKind, _ start: Double, _ end: Double, _ source: AOOuting.Source, name: String? = nil) -> AOOuting {
        AOOuting(id: id, kind: kind, name: name, start: at(start), end: at(end), sources: [source])
    }

    func testAMovieNightIsPutTogetherFromTicketAndPlace() throws {
        // The ticket is known all day; at 19:10 he arrives, and the map says "restaurant" (next door).
        let ticket = outing("mail-1", .cinema, 19.5, 22, .email, name: "Dune, AMC Lincoln Square")
        var log = AOOutingLog.merge([ticket], into: [], now: at(18))
        log = AOOutingLog.merge([ticket, outing("visit-1", .restaurant, 19.17, 20.67, .location, name: "Shake Shack (restaurant)")], into: log, now: at(19.4))
        XCTAssertEqual(log.count, 1)
        XCTAssertEqual(log[0].kind, .cinema)
        XCTAssertEqual(log[0].name, "Dune, AMC Lincoln Square")
        XCTAssertEqual(log[0].start, at(19.17))
        XCTAssertEqual(log[0].sources, [.email, .location])
        XCTAssertEqual(AOOutingLog.current(log, now: at(19.4), locationKnown: true)?.kind, .cinema)
        // Leaving at 22:20 updates the same entry; going to a bar after is another outing.
        log = AOOutingLog.merge([ticket, outing("visit-1", .restaurant, 19.17, 22.33, .location), outing("visit-2", .bar, 22.5, 24, .location)], into: log, now: at(23))
        XCTAssertEqual(log.map(\.kind), [.cinema, .bar])
        XCTAssertEqual(log[0].end, at(22.33))
        // The other way round: there first, ticket found later.
        let late = AOOutingLog.merge([ticket], into: AOOutingLog.merge([outing("visit-1", .restaurant, 19.17, 22.33, .location, name: "Shake Shack")], into: [], now: at(23)), now: at(23))
        XCTAssertEqual(late.count, 1)
        XCTAssertEqual(late[0].kind, .cinema)
        XCTAssertEqual(late[0].start, at(19.17))
        // A ticket he didn't use isn't where he is, when his location is known.
        XCTAssertNil(AOOutingLog.current([ticket], now: at(20), locationKnown: true))
        XCTAssertNotNil(AOOutingLog.current([ticket], now: at(20), locationKnown: false))
    }

    func testWhatOutingsDoToGlucose() throws {
        // 120 at the start, up to 214 about 1 h 50 min in, down to 96.
        func glucose(_ peak: Double) -> [AOGlucosePoint] {
            (0...66).map { i in
                let t = Double(i) / 12
                let g = t <= 1.83 ? 120 + (peak - 120) * t / 1.83 : max(96, peak - (t - 1.83) * 60)
                return AOGlucosePoint(date: at(19.5 + t), mgdl: g)
            }
        }
        var movie = outing("a", .cinema, 19.5, 22, .email)
        XCTAssertEqual(movie.responseEnd, at(25))
        let r = try XCTUnwrap(AOOutingLog.response(glucose(214), start: movie.start, end: movie.responseEnd))
        XCTAssertEqual(r.start, 120)
        XCTAssertEqual(r.peak, 214, accuracy: 3)
        XCTAssertEqual(r.peakAfter, 110, accuracy: 6)
        XCTAssertEqual(r.lowAfter, 96)
        XCTAssertNil(AOOutingLog.response(Array(glucose(214).prefix(30)), start: movie.start, end: movie.responseEnd))   // half the readings missing
        movie.response = r
        var second = outing("b", .cinema, 40, 42, .email)
        second.response = AOOutingLog.response(glucose(160), start: movie.start, end: movie.responseEnd)
        let p = try XCTUnwrap(AOOutingLog.patterns([movie, second, outing("c", .bar, 60, 61, .calendar)]).first)
        XCTAssertEqual(AOOutingLog.patterns([movie, second]).count, 1)
        XCTAssertEqual(p.count, 2)
        XCTAssertEqual(p.over180, 1)
        XCTAssertTrue(AOOutingLog.line(p).hasPrefix("Movies (2 times): glucose rose 6"), AOOutingLog.line(p))
    }

    func testTicketsAreReadOnThePhone() throws {
        let movie = #"""
        <html><script type="application/ld+json">[{"@context":"http://schema.org","@type":"EventReservation","reservationNumber":"X1",
        "reservationFor":{"@type":"ScreeningEvent","name":"Dune: Part Three","startDate":"2026-12-28T19:30:00-05:00","location":{"@type":"MovieTheater","name":"AMC Lincoln Square 13"}}}]</script>Thanks!</html>
        """#
        let m = try XCTUnwrap(AOMailEvent.parse(html: movie, calendar: utc))
        XCTAssertEqual(m.kind, .cinema)
        XCTAssertEqual(m.start, at(24.5))
        XCTAssertEqual(m.place, "AMC Lincoln Square 13")
        let dinner = #"<script type='application/ld+json'>{"@type":"FoodEstablishmentReservation","startTime":"2026-12-28T20:00","reservationFor":{"@type":"FoodEstablishment","name":"Lilia"}}</script>"#
        let d = try XCTUnwrap(AOMailEvent.parse(html: dinner, calendar: utc))
        XCTAssertEqual(d.kind, .restaurant)
        XCTAssertEqual(d.start, at(20))   // no zone: local time
        XCTAssertEqual(d.place, "Lilia")
        XCTAssertNil(AOMailEvent.parse(html: #"<script type="application/ld+json">{"@type":"Order","orderDate":"2026-12-28T10:00:00Z"}</script>"#, calendar: utc))
        XCTAssertNil(AOMailEvent.parse(html: "<p>No data, just text at 7:30 PM</p>", calendar: utc))
        XCTAssertNil(AOMailEvent.parse(html: #"<script type="application/ld+json">{broken"#, calendar: utc))
    }

    func testATicketBoughtWeeksAgoShowsUpOnTheDay() {
        var ticket = AOMailHint(id: "t", from: "AMC Theatres", subject: "Your tickets: Dune", snippet: "Order total $24.50 Tax $1.90", date: at(9, day: 1))
        XCTAssertTrue(AOMailFilter.isPlan(subject: ticket.subject, snippet: ticket.snippet))   // a receipt's tax isn't a tax letter
        XCTAssertFalse(AOMailFilter.isPlan(subject: "Your tax return is ready to book", snippet: ""))
        XCTAssertTrue(AOMailFilter.hints([ticket], now: at(12)).isEmpty)
        ticket.eventStart = at(19.5)
        ticket.venue = "Dune, AMC Lincoln Square"
        XCTAssertEqual(AOMailFilter.hints([ticket], now: at(12)).count, 1)
        XCTAssertTrue(AOMailFilter.hints([ticket], now: at(12, day: 20)).isEmpty)              // not a week early
        var i = input(19.6)
        i.mail = [ticket]
        i.outing = outing("o", .cinema, 19.2, 22, .location, name: "Dune, AMC Lincoln Square")
        i.patterns = ["Movies (3 times): glucose rose 74, peaking 1 h 50 min in; over 180 in 2; under 70 afterwards in 0."]
        let text = AOOutlookPrompt.user(i)
        XCTAssertTrue(text.contains("[for 2026-12-28 19:30 at Dune, AMC Lincoln Square] AMC Theatres"), text)
        XCTAssertTrue(text.contains("Outing now: at the movies (Dune, AMC Lincoln Square)"), text)
        XCTAssertTrue(text.contains("Movies (3 times): glucose rose 74"))
        XCTAssertTrue(AOOutlookFingerprint(i).strong.contains("outing:cinema:o"))
    }

    func testKindsComeFromWholeWords() {
        XCTAssertEqual(AOOutingKind.inferred(from: "Movie with Sam"), .cinema)
        XCTAssertEqual(AOOutingKind.inferred(from: "Dinner @ Lilia"), .restaurant)
        XCTAssertEqual(AOOutingKind.inferred(from: "Flight to Chicago"), .flight)
        XCTAssertEqual(AOOutingKind.inferred(from: "Drinks, maybe"), .bar)
        XCTAssertNil(AOOutingKind.inferred(from: "Barbara 1:1"))
        XCTAssertNil(AOOutingKind.inferred(from: "Design review"))
    }
}
