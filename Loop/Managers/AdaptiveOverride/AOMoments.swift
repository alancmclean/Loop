//
//  AOMoments.swift
//  Loop
//
//  Outings and what they do to your glucose. A cinema ticket in your email, a dinner in your calendar
//  and being at a cinema are put together into one outing ("At the movies, 19:30"), and a few hours
//  later your glucose during and after it is added. Over time this answers "what usually happens when
//  I go to the movies?", for suggestions, the chat, the habit study and Claude mode.
//
//  Everything here happens on the phone and is stored there. It informs Claude; it doesn't change
//  Loop's own glucose forecast or any dosing guard.
//

import Foundation

enum AOOutingKind: String, Codable, CaseIterable {
    case cinema, show, stadium, restaurant, cafe, bar, party, gym, flight, train, hotel, beach, park

    var name: String {
        switch self {
        case .cinema: return "Movies"
        case .show: return "Shows"
        case .stadium: return "Games"
        case .restaurant: return "Eating out"
        case .cafe: return "Cafés"
        case .bar: return "Bars"
        case .party: return "Parties"
        case .gym: return "Gym"
        case .flight: return "Flights"
        case .train: return "Train trips"
        case .hotel: return "Hotels"
        case .beach: return "Beach"
        case .park: return "Parks"
        }
    }

    /// "At the movies": fixed words, so no text from an email or a map ever reaches automatic decisions.
    var here: String {
        switch self {
        case .cinema: return "At the movies"
        case .show: return "At a show"
        case .stadium: return "At a game"
        case .restaurant: return "Eating out"
        case .cafe: return "At a café"
        case .bar: return "At a bar"
        case .party: return "At a party"
        case .gym: return "At the gym"
        case .flight: return "Flying"
        case .train: return "On a train"
        case .hotel: return "At a hotel"
        case .beach: return "At the beach"
        case .park: return "In a park"
        }
    }

    var symbol: String {
        switch self {
        case .cinema: return "popcorn.fill"
        case .show: return "theatermasks.fill"
        case .stadium: return "sportscourt.fill"
        case .restaurant: return "fork.knife"
        case .cafe: return "cup.and.saucer.fill"
        case .bar: return "wineglass.fill"
        case .party: return "party.popper.fill"
        case .gym: return "dumbbell.fill"
        case .flight: return "airplane"
        case .train: return "tram.fill"
        case .hotel: return "bed.double.fill"
        case .beach: return "beach.umbrella.fill"
        case .park: return "tree.fill"
        }
    }

    /// How long one usually lasts, when nothing says when it ends.
    var usualLength: TimeInterval {
        switch self {
        case .cinema, .show, .stadium, .party: return 2.5 * 3600
        case .bar, .beach: return 2 * 3600
        case .restaurant, .park: return 1.5 * 3600
        case .cafe: return 45 * 60
        case .gym: return 3600
        case .flight, .train: return 3 * 3600
        case .hotel: return 10 * 3600
        }
    }

    private static let words: [(AOOutingKind, [String])] = [
        (.cinema, ["cinema", "cinemas", "movie", "movies", "amc", "regal", "cinemark", "alamo drafthouse", "fandango", "atom tickets", "screening", "imax", "film forum", "nitehawk"]),
        (.flight, ["flight", "flights", "boarding", "airlines", "airways"]),
        (.train, ["train", "amtrak", "rail"]),
        (.gym, ["gym", "yoga", "pilates", "crossfit", "climbing", "spin class", "workout"]),
        (.stadium, ["stadium", "arena", "ballpark", "game", "match"]),
        (.show, ["concert", "theater", "theatre", "broadway", "show", "gig", "comedy", "opera", "ballet"]),
        (.bar, ["bar", "drinks", "cocktails", "happy hour", "brewery", "beers", "pub"]),
        (.party, ["party", "birthday", "wedding", "reception"]),
        (.restaurant, ["restaurant", "dinner", "lunch", "brunch", "breakfast", "table for", "resy", "opentable", "tock"]),
        (.cafe, ["coffee", "cafe", "café"]),
        (.hotel, ["hotel", "airbnb"]),
        (.beach, ["beach"]),
    ]

    /// The kind of outing a title or subject is about, if it's clearly one. Whole words only.
    static func inferred(from text: String) -> AOOutingKind? {
        let t = " " + text.lowercased().replacingOccurrences(of: "[^a-z0-9é]+", with: " ", options: .regularExpression) + " "
        return words.first { $0.1.contains { t.contains(" \($0) ") } }?.0
    }
}

struct AOOuting: Codable, Equatable, Identifiable {
    enum Source: String, Codable, CaseIterable { case location, email, calendar }

    /// Glucose from the start until 3 hours after the end.
    struct Response: Codable, Equatable {
        let start: Double
        let peak: Double
        /// Minutes from the start to the peak.
        let peakAfter: Double
        /// Lowest after the peak.
        let lowAfter: Double
        var rise: Double { peak - start }
    }

    let id: String
    var kind: AOOutingKind
    var name: String?
    var start: Date
    var end: Date
    var sources: Set<Source>
    var response: Response?
    /// The visit it was matched with, so leaving updates the same entry.
    var visitID: String?
    /// Tries to read its glucose that found too little.
    var misses = 0

    var responseEnd: Date { min(end.addingTimeInterval(3 * 3600), start.addingTimeInterval(9 * 3600)) }
}

enum AOOutingLog {
    static let keep: TimeInterval = 365 * 86400
    static let maxMisses = 4

    /// One outing seen by several sources becomes one entry. Being there decides when it was;
    /// a ticket or calendar entry decides what it was.
    static func merge(_ found: [AOOuting], into log: [AOOuting], now: Date) -> [AOOuting] {
        var result = log
        for f in found.sorted(by: { $0.start < $1.start }) {
            let isThere = f.sources.contains(.location)
            let near = result.firstIndex { o in
                if o.id == f.id || (isThere && o.visitID == f.id) { return true }
                if isThere, o.visitID != nil { return false }   // two visits are two outings
                let close = o.start < f.end.addingTimeInterval(45 * 60) && f.start < o.end.addingTimeInterval(45 * 60)
                return close && related(o, f)
            }
            guard let i = near else {
                var new = f
                if isThere { new.visitID = f.id }
                result.append(new)
                continue
            }
            var o = result[i]
            // When it was: the visit if there is one, else the ticket or calendar entry.
            if isThere || (o.visitID == nil && o.id == f.id) {
                if abs(o.end.timeIntervalSince(f.end)) > 5 * 60 || abs(o.start.timeIntervalSince(f.start)) > 5 * 60 { o.response = nil; o.misses = 0 }
                o.start = f.start
                o.end = f.end
            }
            // What it was: the ticket or calendar entry if there is one, else the map.
            if isThere {
                o.visitID = f.id
                o.name = o.name ?? f.name
            } else if o.sources == [.location] {
                o.kind = f.kind
                o.name = f.name ?? o.name
            }
            o.sources.formUnion(f.sources)
            result[i] = o
        }
        return result.filter { $0.start > now.addingTimeInterval(-keep) }.sorted { $0.start < $1.start }
    }

    /// Whether two overlapping entries can be the same outing: the same kind, or one is where you are
    /// (possibly the wrong shop front on a busy block) and the other is what you had tickets for.
    private static func related(_ a: AOOuting, _ b: AOOuting) -> Bool {
        if a.kind == b.kind { return true }
        return a.sources.contains(.location) != b.sources.contains(.location)
            && abs(a.start.timeIntervalSince(b.start)) <= 75 * 60
    }

    static func response(_ glucose: [AOGlucosePoint], start: Date, end: Date) -> AOOuting.Response? {
        let g = glucose.filter { $0.date >= start.addingTimeInterval(-15 * 60) && $0.date <= end }.sorted { $0.date < $1.date }
        // At least three quarters of the 5-minute readings, and one near the start.
        guard Double(g.count) >= end.timeIntervalSince(start) / 300 * 0.75, let first = g.first, abs(first.date.timeIntervalSince(start)) <= 20 * 60,
              let peak = g.max(by: { $0.mgdl < $1.mgdl }) else { return nil }
        let low = g.filter { $0.date >= peak.date }.map(\.mgdl).min() ?? peak.mgdl
        return AOOuting.Response(start: first.mgdl, peak: peak.mgdl, peakAfter: max(0, peak.date.timeIntervalSince(start) / 60), lowAfter: low)
    }

    struct Pattern: Equatable, Identifiable {
        let kind: AOOutingKind
        let count: Int
        /// Medians.
        let rise: Double
        let peakAfter: Double
        let over180: Int
        let under70: Int
        var id: String { kind.rawValue }
    }

    static func patterns(_ log: [AOOuting]) -> [Pattern] {
        func median(_ v: [Double]) -> Double {
            let s = v.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
        }
        return AOOutingKind.allCases.compactMap { kind -> Pattern? in
            let r = log.filter { $0.kind == kind }.compactMap(\.response).suffix(12)
            guard !r.isEmpty else { return nil }
            return Pattern(kind: kind, count: r.count, rise: median(r.map(\.rise)), peakAfter: median(r.map(\.peakAfter)),
                           over180: r.filter { $0.peak > 180 }.count, under70: r.filter { $0.lowAfter < 70 }.count)
        }.sorted { $0.count > $1.count }
    }

    static func hours(_ minutes: Double) -> String {
        let m = Int((minutes / 10).rounded()) * 10
        return m < 60 ? "\(m) min" : m % 60 == 0 ? "\(m / 60) h" : "\(m / 60) h \(m % 60) min"
    }

    /// "Movies (3 times): glucose rose 74, peaking 1 h 50 min in; over 180 in 2; under 70 after in 0."
    static func line(_ p: Pattern) -> String {
        "\(p.kind.name) (\(p.count) time\(p.count == 1 ? "" : "s")): glucose rose \(Int(p.rise.rounded())), peaking \(hours(p.peakAfter)) in; over 180 in \(p.over180); under 70 afterwards in \(p.under70)."
    }

    /// The outing you're on, or about to be: being there counts; without location, a ticket or entry does.
    static func current(_ log: [AOOuting], now: Date, locationKnown: Bool) -> AOOuting? {
        log.last { o in
            guard o.start <= now, now < o.end else { return false }
            return o.sources.contains(.location) || !locationKnown
        }
    }
}

// MARK: - When and where, from an email (on the phone)

/// Tickets and reservations usually carry a machine-readable copy of themselves (schema.org JSON-LD).
/// It's read on the phone; the email's text isn't kept or sent.
enum AOMailEvent {
    struct Found: Equatable {
        var name: String?
        var start: Date
        var end: Date?
        var place: String?
        var kind: AOOutingKind?
    }

    static func parse(html: String, calendar: Calendar) -> Found? {
        var search = html[...]
        while let tag = search.range(of: "application/ld+json", options: .caseInsensitive) {
            guard let open = search.range(of: ">", range: tag.upperBound..<search.endIndex),
                  let close = search.range(of: "</script", options: .caseInsensitive, range: open.upperBound..<search.endIndex) else { return nil }
            let json = String(search[open.upperBound..<close.lowerBound])
            if let value = try? JSONSerialization.jsonObject(with: Data(json.utf8)), let found = find(value, calendar: calendar) { return found }
            search = search[close.upperBound...]
        }
        return nil
    }

    private static func find(_ value: Any, calendar: Calendar) -> Found? {
        if let list = value as? [Any] { return list.lazy.compactMap { find($0, calendar: calendar) }.first }
        guard let o = value as? [String: Any] else { return nil }
        if let graph = o["@graph"] { return find(graph, calendar: calendar) }
        let type = (o["@type"] as? String ?? "").lowercased()
        let subject = (o["reservationFor"] as? [String: Any]) ?? ((o["reservationFor"] as? [[String: Any]])?.first) ?? o
        let inner = (subject["@type"] as? String ?? "").lowercased()
        guard type.contains("reservation") || inner.contains("event") || inner.contains("flight") else { return nil }

        func text(_ v: Any?) -> String? {
            if let s = v as? String { return s.isEmpty ? nil : s }
            if let d = v as? [String: Any] { return text(d["name"]) }
            return nil
        }
        let dates = [o["startTime"], subject["startDate"], subject["departureTime"], o["checkinTime"], o["checkinDate"]]
        guard let start = dates.lazy.compactMap({ date($0, calendar: calendar) }).first else { return nil }
        let end = [o["endTime"], subject["endDate"], subject["arrivalTime"]].lazy.compactMap { date($0, calendar: calendar) }.first.flatMap { $0 > start ? $0 : nil }
        let name = text(subject["name"]) ?? text(o["name"])
        let place = text(subject["location"]) ?? (type.contains("food") ? name : nil) ?? text(subject["arrivalAirport"])
        var kind: AOOutingKind?
        if type.contains("food") { kind = .restaurant }
        else if type.contains("flight") || inner.contains("flight") { kind = .flight }
        else if type.contains("train") { kind = .train }
        else if type.contains("lodging") { kind = .hotel }
        else if inner.contains("screening") { kind = .cinema }
        else if inner.contains("sports") { kind = .stadium }
        kind = kind ?? AOOutingKind.inferred(from: [place, name].compactMap { $0 }.joined(separator: " "))
        if kind == nil, inner.contains("music") || inner.contains("theater") || inner.contains("comedy") { kind = .show }
        return Found(name: name, start: start, end: end, place: place, kind: kind)
    }

    /// ISO 8601 with a time. Without a zone it's taken as local time. A bare date isn't precise enough.
    static func date(_ value: Any?, calendar: Calendar) -> Date? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespaces), text.contains("T") else { return nil }
        let zoned = ISO8601DateFormatter()
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withInternetDateTime, .withFractionalSeconds]] {
            zoned.formatOptions = options
            if let d = zoned.date(from: text) { return d }
        }
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mmXXXXX"] {
            if let d = AOOutlookPrompt.formatter(calendar, format).date(from: text) { return d }
        }
        return nil
    }
}
