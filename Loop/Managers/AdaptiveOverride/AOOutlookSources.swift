//
//  AOOutlookSources.swift
//  Loop
//
//  Where the look ahead gets its facts: the iPhone's calendars (EventKit), where you are
//  (Core Location visits and significant changes, low power), and Gmail (read only, your own Google
//  sign-in). Each is off until you connect it with a tap; none ever asks for permission by itself.
//

import AuthenticationServices
import CoreLocation
import CryptoKit
import EventKit
import Foundation
import MapKit
import Security
import UIKit
import os.log

// MARK: - Calendar

enum AOCalendarSource {
    static var isAuthorized: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    static var isDenied: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        return s == .denied || s == .restricted || s == .writeOnly
    }

    /// Only from a tap in settings.
    static func requestAccess() async -> Bool {
        (try? await EKEventStore().requestFullAccessToEvents()) ?? false
    }

    /// Events from an hour (or `back`) ago to `hours` ahead. Skips birthdays, holidays, declined and cancelled ones.
    static func events(now: Date, hours: Double, back: TimeInterval = 3600) -> [AOUpcomingEvent] {
        guard isAuthorized else { return [] }
        let store = EKEventStore()
        let calendars = store.calendars(for: .event).filter { $0.type != .birthday && $0.type != .subscription }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-back), end: now.addingTimeInterval(hours * 3600), calendars: calendars)
        var seen = Set<String>()
        return store.events(matching: predicate).compactMap { e -> AOUpcomingEvent? in
            guard e.status != .canceled, let start = e.startDate, let end = e.endDate else { return nil }
            if let me = e.attendees?.first(where: { $0.isCurrentUser }), me.participantStatus == .declined { return nil }
            let title = AOMailFilter.clean(e.title ?? "Busy", limit: 80)
            // The same meeting in two calendars counts once.
            guard seen.insert("\(title)|\(start.timeIntervalSince1970)").inserted else { return nil }
            let location = e.location.map { AOMailFilter.clean($0, limit: 60) }.flatMap { $0.isEmpty ? nil : $0 }
            return AOUpcomingEvent(id: e.calendarItemIdentifier, title: title, location: location, start: start, end: end, allDay: e.isAllDay)
        }
    }
}

// MARK: - Location

/// Visits and significant changes: iOS does the work with cell towers and Wi-Fi, so it costs almost no
/// battery and keeps working in the background. Everything is stored on the phone; only words like
/// "Home" or a café's name are ever sent.
@MainActor
final class AOLocationSource: NSObject, CLLocationManagerDelegate {
    struct State: Codable {
        var visits: [AOVisit] = []
        var places: [AOPlace] = []
        var latitude: Double?
        var longitude: Double?
        var updatedAt: Date?
        /// Places already looked up in Apple Maps, found or not.
        var lookedUp: Set<String> = []
    }

    private(set) var state = AOFileStore.load("ClaudePlaces", as: State.self) ?? State()
    private var manager: CLLocationManager?
    private var isMonitoring = false
    private var isNaming = false
    /// What tickets and the calendar say you should be at now: picks the cinema over the restaurant next door.
    var expected: () -> AOOutingKind? = { nil }
    var onChange: () -> Void = {}
    var onAuthorization: () -> Void = {}

    static var status: CLAuthorizationStatus { CLLocationManager().authorizationStatus }

    private func makeManager() -> CLLocationManager {
        if let manager { return manager }
        let m = CLLocationManager()
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager = m
        return m
    }

    /// Only from a tap in settings. iOS asks for "While Using" first and offers "Always" later.
    func requestAccess() {
        let m = makeManager()
        switch m.authorizationStatus {
        case .notDetermined, .authorizedWhenInUse: m.requestAlwaysAuthorization()
        default: break
        }
    }

    var isAuthorized: Bool {
        let s = makeManager().authorizationStatus
        return s == .authorizedAlways || s == .authorizedWhenInUse
    }

    /// Starts watching if it's already allowed; never asks.
    func startIfAllowed() {
        guard isAuthorized, !isMonitoring else { return }
        isMonitoring = true
        let m = makeManager()
        m.startMonitoringVisits()
        if CLLocationManager.significantLocationChangeMonitoringAvailable() { m.startMonitoringSignificantLocationChanges() }
        m.requestLocation()
    }

    func stop() {
        manager?.stopMonitoringVisits()
        manager?.stopMonitoringSignificantLocationChanges()
        isMonitoring = false
    }

    func forgetPlaces() {
        state = State()
        AOFileStore.save(state, "ClaudePlaces")
    }

    /// A fresh fix while the app is open.
    func refresh(now: Date) {
        guard isMonitoring, UIApplication.shared.applicationState == .active,
              state.updatedAt.map({ now.timeIntervalSince($0) > 10 * 60 }) ?? true else { return }
        manager?.requestLocation()
    }

    // MARK: What it knows

    func placeNow(_ now: Date) -> AOPlaceNow? {
        guard let lat = state.latitude, let lon = state.longitude, let at = state.updatedAt, now.timeIntervalSince(at) < 24 * 3600 else { return nil }
        return AOPlaceLearner.now(places: state.places, latitude: lat, longitude: lon, visit: state.visits.last)
    }

    /// "Home until 08:40", "Work 09:10–17:35"… for visits since `start`, oldest first.
    func visitLines(since start: Date, calendar: Calendar, withDay: Bool) -> [String] {
        let time = AOOutlookPrompt.formatter(calendar, "HH:mm"), day = AOOutlookPrompt.formatter(calendar, "EEE MM-dd")
        return state.visits.filter { ($0.departure ?? .distantFuture) > start }.map { v in
            let place = AOPlaceLearner.nearest(state.places, latitude: v.latitude, longitude: v.longitude)
            let name = place.flatMap { $0.meters <= AOPlaceLearner.radius ? $0.place.name : nil } ?? "elsewhere"
            let from = v.arrival > start || withDay ? time.string(from: v.arrival) : ""
            return (withDay ? day.string(from: v.arrival) + " " : "") + "\(name) \(from)–\(v.departure.map { time.string(from: $0) } ?? "now")"
        }
    }

    /// Visits to places of a kind that counts as an outing, since `start`.
    func outings(since start: Date, now: Date) -> [AOOuting] {
        state.visits.filter { ($0.departure ?? now) > start }.compactMap { v in
            guard let near = AOPlaceLearner.nearest(state.places, latitude: v.latitude, longitude: v.longitude), near.meters <= AOPlaceLearner.radius,
                  let kind = near.place.kind else { return nil }
            // Ten minutes at least: walking past a bar isn't an outing.
            guard (v.departure ?? now).timeIntervalSince(v.arrival) >= 10 * 60 else { return nil }
            let end = v.departure ?? max(v.arrival.addingTimeInterval(kind.usualLength), now.addingTimeInterval(20 * 60))
            return AOOuting(id: "visit-\(Int(v.arrival.timeIntervalSince1970))", kind: kind, name: near.place.name, start: v.arrival, end: end, sources: [.location])
        }
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last, l.horizontalAccuracy >= 0, l.horizontalAccuracy < 2000 else { return }
        let lat = l.coordinate.latitude, lon = l.coordinate.longitude, at = l.timestamp
        Task { @MainActor in self.moved(lat, lon, at) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let lat = visit.coordinate.latitude, lon = visit.coordinate.longitude
        let arrival = visit.arrivalDate, departure = visit.departureDate
        Task { @MainActor in self.visited(lat, lon, arrival: arrival, departure: departure) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.onAuthorization()
        }
    }

    private func moved(_ lat: Double, _ lon: Double, _ at: Date) {
        guard state.updatedAt.map({ at >= $0 }) ?? true else { return }
        let before = placeNow(at)?.label
        state.latitude = lat; state.longitude = lon; state.updatedAt = at
        AOFileStore.save(state, "ClaudePlaces")
        if placeNow(at)?.label != before { onChange() }
    }

    private func visited(_ lat: Double, _ lon: Double, arrival: Date, departure: Date) {
        let now = Date()
        // iOS uses the distant past/future for an arrival or departure it doesn't know.
        let arrived = arrival < now.addingTimeInterval(-30 * 86400) ? nil : arrival
        let left = departure > now.addingTimeInterval(86400) ? nil : departure
        if let i = state.visits.lastIndex(where: { AOPlaceLearner.meters(($0.latitude, $0.longitude), (lat, lon)) <= AOPlaceLearner.radius && $0.departure == nil }) {
            state.visits[i].departure = left
        } else {
            guard let start = arrived ?? left?.addingTimeInterval(-3600) else { return }
            // Being somewhere new means having left the last place.
            for i in state.visits.indices where state.visits[i].departure == nil { state.visits[i].departure = max(start, state.visits[i].arrival) }
            state.visits.append(AOVisit(latitude: lat, longitude: lon, arrival: start, departure: left))
        }
        state.visits = state.visits.filter { $0.arrival > now.addingTimeInterval(-60 * 86400) }.suffix(600)
        state.places = AOPlaceLearner.places(state.visits, known: state.places, now: now, calendar: .current)
        if left == nil { state.latitude = lat; state.longitude = lon; state.updatedAt = now }
        AOFileStore.save(state, "ClaudePlaces")
        onChange()
        Task { await nameCurrentPlace() }
    }

    /// Asks Apple Maps what's at an unnamed place you've stopped at: a café, a gym, an airport.
    private func nameCurrentPlace() async {
        guard !isNaming, let lat = state.latitude, let lon = state.longitude,
              let near = AOPlaceLearner.nearest(state.places, latitude: lat, longitude: lon), near.meters <= AOPlaceLearner.radius,
              near.place.name == nil, !state.lookedUp.contains(near.place.id) else { return }
        isNaming = true
        defer { isNaming = false }
        let center = CLLocationCoordinate2D(latitude: near.place.latitude, longitude: near.place.longitude)
        let request = MKLocalPointsOfInterestRequest(center: center, radius: 120)
        let kinds: [(MKPointOfInterestCategory, String, AOOutingKind?)] = [
            (.restaurant, "restaurant", .restaurant), (.cafe, "café", .cafe), (.bakery, "bakery", .cafe), (.brewery, "brewery", .bar), (.winery, "winery", .bar),
            (.nightlife, "bar", .bar), (.fitnessCenter, "gym", .gym), (.airport, "airport", .flight), (.publicTransport, "station", nil), (.stadium, "stadium", .stadium),
            (.theater, "theater", .show), (.movieTheater, "cinema", .cinema), (.hospital, "hospital", nil), (.hotel, "hotel", .hotel), (.foodMarket, "food shop", nil),
            (.park, "park", .park), (.beach, "beach", .beach),
        ]
        request.pointOfInterestFilter = MKPointOfInterestFilter(including: kinds.map(\.0))
        guard let response = try? await MKLocalSearch(request: request).start() else { return }   // offline: tried again at the next visit
        let here = CLLocation(latitude: center.latitude, longitude: center.longitude)
        func meters(_ item: MKMapItem) -> Double { item.placemark.location?.distance(from: here) ?? .infinity }
        func entry(_ item: MKMapItem) -> (MKPointOfInterestCategory, String, AOOutingKind?)? { kinds.first { $0.0 == item.pointOfInterestCategory } }
        let nearest = response.mapItems.sorted { meters($0) < meters($1) }
        let wanted = expected()
        let match = wanted.flatMap { kind in nearest.first { entry($0)?.2 == kind } }
        let best = match ?? nearest.first { meters($0) <= 70 }
        state.lookedUp.insert(near.place.id)
        if let best, let i = state.places.firstIndex(where: { $0.id == near.place.id }) {
            let what = entry(best)
            state.places[i].name = [best.name, what.map { "(\($0.1))" }].compactMap { $0 }.joined(separator: " ")
            state.places[i].kind = what?.2
            onChange()
        }
        AOFileStore.save(state, "ClaudePlaces")
    }
}

// MARK: - Gmail (read only)

/// Signs in with your own Google OAuth client (an iOS client in a "Personal" Google Cloud project), so
/// no one else is involved: tokens stay in this phone's Keychain. Only messages matching
/// `AOMailFilter`'s searches are looked at. Claude gets their sender, subject and preview line, plus the
/// event's name, time and place when a ticket carries them; the email's text never leaves the phone.
actor AOGmailSource {
    static let shared = AOGmailSource()
    static let scope = "https://www.googleapis.com/auth/gmail.readonly"

    struct Cache: Codable {
        /// Every message looked at, so each is fetched once. Those that aren't plans keep no text.
        var seen: [String: Date] = [:]
        var hints: [AOMailHint] = []
        var checkedAt: Date?
        var ticketsAt: Date?
    }

    /// Outings with a ticket or reservation, past (up to two months) and coming.
    func outings() -> [AOOuting] {
        cache.hints.compactMap { h in
            guard let start = h.eventStart, let kind = h.kind else { return nil }
            return AOOuting(id: "mail-" + h.id, kind: kind, name: h.venue, start: start, end: h.eventEnd ?? start.addingTimeInterval(kind.usualLength), sources: [.email])
        }
    }

    /// The HTML part of a message, wherever it's nested.
    private static func html(_ part: [String: Any]) -> String? {
        if part["mimeType"] as? String == "text/html", let data = (part["body"] as? [String: Any])?["data"] as? String {
            var b = data.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            return Data(base64Encoded: b).map { String(decoding: $0, as: UTF8.self) }
        }
        for child in part["parts"] as? [[String: Any]] ?? [] { if let found = html(child) { return found } }
        return nil
    }

    private var cache = AOFileStore.load("ClaudeMail", as: Cache.self) ?? Cache()
    private var access: (token: String, expires: Date)?

    static let checkEvery: TimeInterval = 30 * 60

    nonisolated static var isConnected: Bool { AOGoogleKeychain.refreshToken != nil && clientID != nil }

    /// "1234-abc.apps.googleusercontent.com"
    nonisolated static var clientID: String? {
        get { UserDefaults.standard.string(forKey: "com.loopkit.Loop.Outlook.googleClientID") }
        set { UserDefaults.standard.set(newValue, forKey: "com.loopkit.Loop.Outlook.googleClientID") }
    }

    nonisolated static func cleanClientID(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasSuffix(".apps.googleusercontent.com") && t.count > 35 && !t.contains(" ") ? t : nil
    }

    private static func scheme(_ clientID: String) -> String {
        "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }

    // MARK: Sign in

    @MainActor private static var session: ASWebAuthenticationSession?
    @MainActor private static let presenter = Presenter()

    @MainActor private final class Presenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func random() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    /// Google's sign-in page in a system browser sheet. Returns nil when it worked, else why not.
    @MainActor
    static func connect(clientID: String) async -> String? {
        let verifier = random(), state = random()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let redirect = scheme(clientID) + ":/oauth2redirect"
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"), URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge), URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        guard let url = c.url else { return "That client ID doesn't look right." }
        let result: Result<URL, Error> = await withCheckedContinuation { continuation in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme(clientID)) { url, error in
                if let url { continuation.resume(returning: .success(url)) } else {
                    continuation.resume(returning: .failure(error ?? AOAssistantError("Sign-in was cancelled.")))
                }
            }
            s.presentationContextProvider = presenter
            session = s
            if !s.start() { /* the completion handler reports it */ }
        }
        session = nil
        switch result {
        case .failure(let error):
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return "Sign-in was cancelled." }
            return error.localizedDescription
        case .success(let callback):
            let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func item(_ name: String) -> String? { items.first { $0.name == name }?.value }
            guard item("state") == state else { return "The sign-in reply didn't match. Try again." }
            guard let code = item("code") else { return "Google said: \(item("error") ?? "no code")." }
            return await shared.finish(code: code, verifier: verifier, redirect: redirect, clientID: clientID)
        }
    }

    private func finish(code: String, verifier: String, redirect: String, clientID: String) async -> String? {
        switch await token(["client_id": clientID, "code": code, "code_verifier": verifier, "grant_type": "authorization_code", "redirect_uri": redirect]) {
        case .failure(let error): return error.message
        case .success(let object):
            guard (object["scope"] as? String ?? "").components(separatedBy: " ").contains(Self.scope) else {
                return "Reading email wasn't ticked on Google's page. Try again and allow it."
            }
            guard let refresh = object["refresh_token"] as? String else { return "Google didn't return a lasting sign-in. Try again." }
            AOGoogleKeychain.refreshToken = refresh
            Self.clientID = clientID
            keep(object)
            cache = Cache()
            return nil
        }
    }

    func disconnect() async {
        if let token = AOGoogleKeychain.refreshToken, let url = URL(string: "https://oauth2.googleapis.com/revoke") {
            var r = URLRequest(url: url, timeoutInterval: 15)
            r.httpMethod = "POST"
            r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            r.httpBody = Self.form(["token": token])
            _ = try? await URLSession.shared.data(for: r)
        }
        AOGoogleKeychain.refreshToken = nil
        access = nil
        cache = Cache()
        AOFileStore.save(cache, "ClaudeMail")
    }

    private static func form(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return Data(fields.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }.joined(separator: "&").utf8)
    }

    private func token(_ fields: [String: String]) async -> Result<[String: Any], AOAssistantError> {
        guard let url = URL(string: "https://oauth2.googleapis.com/token") else { return .failure(AOAssistantError("Bad URL")) }
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = Self.form(fields)
        do {
            let (data, _) = try await URLSession.shared.data(for: r)
            let object = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if let error = object["error"] as? String {
                return .failure(AOAssistantError(error == "invalid_grant" ? "expired" : (object["error_description"] as? String) ?? error))
            }
            return .success(object)
        } catch {
            return .failure(AOAssistantError(error.localizedDescription))
        }
    }

    private func keep(_ object: [String: Any]) {
        guard let token = object["access_token"] as? String else { return }
        let seconds = (object["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        access = (token, Date().addingTimeInterval(seconds - 120))
    }

    private func accessToken() async -> Result<String, AOAssistantError> {
        if let access, access.expires > Date() { return .success(access.token) }
        guard let refresh = AOGoogleKeychain.refreshToken, let id = Self.clientID else { return .failure(AOAssistantError("Not connected")) }
        switch await token(["client_id": id, "grant_type": "refresh_token", "refresh_token": refresh]) {
        case .failure(let error):
            if error.message == "expired" {
                AOGoogleKeychain.refreshToken = nil
                return .failure(AOAssistantError("Gmail needs you to sign in again."))
            }
            return .failure(error)
        case .success(let object):
            keep(object)
            return access.map { .success($0.token) } ?? .failure(AOAssistantError("No access token"))
        }
    }

    // MARK: Reading

    /// Emails that look like plans. Asks Gmail at most every 30 minutes, and for each message once.
    func hints(now: Date, force: Bool = false) async -> (hints: [AOMailHint], error: String?) {
        guard Self.isConnected else { return ([], nil) }
        let current = AOMailFilter.hints(cache.hints, now: now)
        if !force, let at = cache.checkedAt, now.timeIntervalSince(at) < Self.checkEvery { return (current, nil) }
        let bearer: String
        switch await accessToken() {
        case .failure(let error): return (current, error.message)
        case .success(let t): bearer = t
        }
        var ids: [String] = []
        // The long look back for tickets is only needed once in a while; new ones are in the recent search too.
        let isDue = cache.ticketsAt.map { now.timeIntervalSince($0) > 12 * 3600 } ?? true
        for (query, count) in [(AOMailFilter.query, "25")] + (isDue ? [(AOMailFilter.ticketQuery, "60")] : []) {
            var c = URLComponents(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages")!
            c.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "maxResults", value: count)]
            guard let list = await get(c.url, bearer) else { return (current, "Gmail couldn't be reached.") }
            if let error = list["error"] as? [String: Any] { return (current, (error["message"] as? String) ?? "Gmail refused the request.") }
            ids += (list["messages"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        }
        cache.checkedAt = now
        if isDue { cache.ticketsAt = now }
        for id in ids where cache.seen[id] == nil {
            let fields = "format=metadata&metadataHeaders=Subject&metadataHeaders=From&fields=id,snippet,internalDate,payload/headers"
            guard let message = await get(URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(id)?\(fields)"), bearer),
                  message["id"] != nil else { continue }
            cache.seen[id] = now
            let headers = (message["payload"] as? [String: Any])?["headers"] as? [[String: Any]] ?? []
            func header(_ name: String) -> String { headers.first { ($0["name"] as? String)?.lowercased() == name }?["value"] as? String ?? "" }
            let subject = AOMailFilter.clean(header("subject"), limit: 100), snippet = AOMailFilter.clean(message["snippet"] as? String ?? "")
            guard AOMailFilter.isPlan(subject: subject, snippet: snippet) else { continue }
            // "Resy <hello@resy.com>" → "Resy"
            let from = AOMailFilter.clean(header("from").components(separatedBy: "<")[0].replacingOccurrences(of: "\"", with: ""), limit: 40)
            let ms = (message["internalDate"] as? String).flatMap(Double.init) ?? now.timeIntervalSince1970 * 1000
            var hint = AOMailHint(id: id, from: from, subject: subject, snippet: snippet, date: Date(timeIntervalSince1970: ms / 1000))
            // The time and place, from the ticket's own data. Read here and thrown away.
            if let full = await get(URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(id)?format=full&fields=payload"), bearer),
               let payload = full["payload"] as? [String: Any], let html = Self.html(payload), let event = AOMailEvent.parse(html: html, calendar: .current) {
                hint.eventStart = event.start
                hint.eventEnd = event.end
                hint.venue = [event.name, event.place].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                    .joined(separator: ", ").nilIfEmpty.map { AOMailFilter.clean($0, limit: 60) }
                hint.kind = event.kind
            }
            hint.kind = hint.kind ?? AOOutingKind.inferred(from: from + " " + subject)
            cache.hints.append(hint)
        }
        cache.seen = cache.seen.filter { $0.value > now.addingTimeInterval(-70 * 86400) }
        cache.hints = Array(cache.hints.filter { ($0.eventStart ?? $0.date) > now.addingTimeInterval(-60 * 86400) }.suffix(150))
        AOFileStore.save(cache, "ClaudeMail")
        return (AOMailFilter.hints(cache.hints, now: now), nil)
    }

    private func get(_ url: URL?, _ bearer: String) async -> [String: Any]? {
        guard let url else { return nil }
        var r = URLRequest(url: url, timeoutInterval: 20)
        r.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        guard let (data, _) = try? await URLSession.shared.data(for: r) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The Google sign-in, kept like the Anthropic key: this phone only, readable after the first unlock.
enum AOGoogleKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.loopkit.Loop.Outlook.Google",
         kSecAttrAccount as String: "refresh-token"]
    }

    static var refreshToken: String? {
        get {
            var q = query
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
        set {
            SecItemDelete(query as CFDictionary)
            guard let newValue, !newValue.isEmpty else { return }
            var q = query
            q[kSecValueData as String] = Data(newValue.utf8)
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

// MARK: - Files

/// Small JSON files in Application Support, readable in the background after the first unlock and left
/// out of backups (places and mail previews are personal).
enum AOFileStore {
    private static func url(_ name: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent(name + ".json")
    }

    static func load<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        url(name).flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func save<T: Encodable>(_ value: T, _ name: String) {
        guard var url = Self.url(name), let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
