import Foundation
import Observation

/// Oliver's open meeting times, from his public Google Calendar feed (Calendly as backup).
/// Refreshes every 5 minutes.
@Observable @MainActor
final class OliverCalendar {
    static let shared = OliverCalendar()

    struct Slot: Identifiable, Hashable { let start: Date; var id: Date { start } }

    private(set) var slots: [Slot] = []
    private(set) var status = ""
    private(set) var loadedAt = Date.distantPast
    private var timer: Timer?

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in OliverCalendar.shared.refresh() }
        }
    }

    func refresh() { Task { await load() } }

    /// Gets fresh times now. Tries a direct request first, then asks from inside a hidden
    /// Calendly page (like a real browser), since Calendly can refuse plain requests.
    /// Oliver's public Google Calendar feed (iCal). Busy times only; repeats already expanded.
    static var icsURL: String {
        let v = (UserDefaults.standard.string(forKey: "oliverICS") ?? "").trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? "https://calendar.google.com/calendar/ical/oliver%40clarityconsulting.io/public/basic.ics" : v
    }
    /// Oliver's bookable hours, in his time zone.
    static let zone = TimeZone(identifier: "America/Los_Angeles")!
    static let dayStart = 9, dayEnd = 17, minutes = 30

    func load() async {
        do {
            let times = try await Self.icsTimes(Self.icsURL)
            slots = times.map { Slot(start: $0) }
            loadedAt = Date()
            status = times.isEmpty ? "No open times in the next 5 working days" : ""
            Log.add("calendar", "Oliver's Google Calendar: \(times.count) open times, first \(times.first.map { $0.formatted() } ?? "none")")
            return
        } catch {
            Log.add("calendar", "Google Calendar feed failed (\(error.localizedDescription)): trying Calendly")
        }
        let link = CalendlyBooker.shared.eventURL
        guard !link.isEmpty else {
            slots = []
            status = "Add Oliver's Calendly meeting link (gear next to Book meeting)"
            Log.add("calendar", "no Calendly meeting link saved: no open times")
            return
        }
        var times: [Date]?
        do { times = try await Self.calendlyTimes(link) } catch {
            Log.add("calendar", "Calendly direct request failed (\(error.localizedDescription)): trying inside a Calendly page")
            do { times = try await CalendlyBooker.shared.timesInPage(link) } catch {
                Log.add("calendar", "Calendly page request failed too: \(error.localizedDescription)")
            }
        }
        guard let times else { status = "Couldn't read Calendly times (see Live log)"; return }
        slots = times.map { Slot(start: $0) }
        loadedAt = Date()
        status = times.isEmpty ? "No open Calendly times in the next 9 days" : ""
        Log.add("calendar", "Calendly: \(times.count) open times, first \(times.first.map { $0.formatted() } ?? "none")")
    }

    nonisolated static func calendlyTimes(_ link: String) async throws -> [Date] {
        guard let u = URL(string: link), u.pathComponents.count >= 3 else { throw URLError(.badURL) }
        let profile = u.pathComponents[1], slug = u.pathComponents[2]
        func get(_ s: String) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: s)!)
            req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            let (d, r) = try await URLSession.shared.data(for: req)
            let code = (r as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                throw NSError(domain: "Calendly", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) from \(URL(string: s)?.path ?? s): \(String(decoding: d.prefix(200), as: UTF8.self))"])
            }
            return j
        }
        let lookup = try await get("https://calendly.com/api/booking/event_types/lookup?event_type_slug=\(slug)&profile_slug=\(profile)")
        guard let uuid = lookup["uuid"] as? String else { throw NSError(domain: "Calendly", code: 0, userInfo: [NSLocalizedDescriptionKey: "no meeting found for \(profile)/\(slug): check the link"]) }
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.dateFormat = "yyyy-MM-dd"
        let from = day.string(from: Date()), to = day.string(from: Date().addingTimeInterval(9 * 86400))
        let tz = TimeZone.current.identifier.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "UTC"
        let range = try await get("https://calendly.com/api/booking/event_types/\(uuid)/calendar/range?timezone=\(tz)&diagnostics=false&range_start=\(from)&range_end=\(to)")
        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter(); isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: [Date] = []
        for d in (range["days"] as? [[String: Any]]) ?? [] {
            for spot in (d["spots"] as? [[String: Any]]) ?? [] where (spot["status"] as? String ?? "available") == "available" {
                if let t = spot["start_time"] as? String, let date = iso.date(from: t) ?? isoFrac.date(from: t) { out.append(date) }
            }
        }
        return out.sorted()
    }

    /// Reads the iCal feed and lists open 30 minute times: weekdays, 9 to 5 Pacific, next 5 working
    /// days, at least 2 hours out. Any busy event (including all-day ones) blocks its time.
    nonisolated static func icsTimes(_ link: String, now: Date = Date()) async throws -> [Date] {
        guard let url = URL(string: link) else { throw URLError(.badURL) }
        let (d, r) = try await URLSession.shared.data(from: url)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw NSError(domain: "ICS", code: code, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code)"]) }
        return freeSlots(busy: parseICS(String(decoding: d, as: UTF8.self)), now: now)
    }

    nonisolated static func parseICS(_ text: String) -> [DateInterval] {
        let unfolded = text.replacingOccurrences(of: "\r\n ", with: "").replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\r\n", with: "\n")
        let utc = DateFormatter(); utc.locale = Locale(identifier: "en_US_POSIX"); utc.timeZone = TimeZone(identifier: "UTC"); utc.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let local = DateFormatter(); local.locale = Locale(identifier: "en_US_POSIX"); local.dateFormat = "yyyyMMdd'T'HHmmss"
        let day = DateFormatter(); day.locale = Locale(identifier: "en_US_POSIX"); day.timeZone = zone; day.dateFormat = "yyyyMMdd"
        func date(_ line: Substring) -> Date? {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let params = line[..<colon], v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if v.count == 8 { return day.date(from: v) }
            if v.hasSuffix("Z") { return utc.date(from: v) }
            if let r = params.range(of: "TZID=") { local.timeZone = TimeZone(identifier: String(params[r.upperBound...]).components(separatedBy: ";")[0]) ?? zone } else { local.timeZone = zone }
            return local.date(from: v)
        }
        var out: [DateInterval] = []
        for ev in unfolded.components(separatedBy: "BEGIN:VEVENT").dropFirst() {
            var start: Date?, end: Date?, free = false, cancelled = false
            for line in ev.split(separator: "\n") {
                if line.hasPrefix("DTSTART") { start = date(line) }
                else if line.hasPrefix("DTEND") { end = date(line) }
                else if line.hasPrefix("TRANSP:TRANSPARENT") { free = true }
                else if line.hasPrefix("STATUS:CANCELLED") { cancelled = true }
            }
            guard let start, !free, !cancelled else { continue }
            let e = end ?? start.addingTimeInterval(3600)
            if e > start { out.append(DateInterval(start: start, end: e)) }
        }
        return out
    }

    nonisolated static func freeSlots(busy: [DateInterval], now: Date) -> [Date] {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = zone
        let earliest = now.addingTimeInterval(2 * 3600)
        var out: [Date] = [], day = cal.startOfDay(for: now), days = 0
        while days < 5 {
            if !cal.isDateInWeekend(day) {
                days += 1
                var t = cal.date(bySettingHour: dayStart, minute: 0, second: 0, of: day)!
                let close = cal.date(bySettingHour: dayEnd, minute: 0, second: 0, of: day)!
                while t.addingTimeInterval(Double(minutes * 60)) <= close {
                    let slotEnd = t.addingTimeInterval(Double(minutes * 60))
                    if t >= earliest, !busy.contains(where: { $0.start < slotEnd && $0.end > t }) { out.append(t) }
                    t = slotEnd
                }
            }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        return out
    }

    /// Turns Calendly's day/spot list into dates.
    nonisolated static func parseSpots(_ range: [String: Any]) -> [Date] {
        let iso = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter(); isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var out: [Date] = []
        for d in (range["days"] as? [[String: Any]]) ?? [] {
            for spot in (d["spots"] as? [[String: Any]]) ?? [] where (spot["status"] as? String ?? "available") == "available" {
                if let t = spot["start_time"] as? String, let date = iso.date(from: t) ?? isoFrac.date(from: t) { out.append(date) }
            }
        }
        return out.sorted()
    }

}
