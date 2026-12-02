import EventKit
import Foundation
import Observation

/// Oliver's open meeting times, read from the calendars on this Mac (Calendar app: his calendar
/// shared with or subscribed by the rep). Busy events block time; "free" and all-day events don't.
/// The AI agent can book a meeting (`book`); nothing else is changed.
@Observable @MainActor
final class OliverCalendar {
    static let shared = OliverCalendar()

    struct Slot: Identifiable, Hashable { let start: Date; var id: Date { start } }

    private(set) var slots: [Slot] = []
    private(set) var status = ""
    private(set) var calendars: [(id: String, title: String, source: String)] = []
    private let store = EKEventStore()
    private var timer: Timer?

    /// Which calendars count as Oliver's (Settings). Empty = any calendar named "Oliver".
    var chosenIDs: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "oliverCalendarIDs") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "oliverCalendarIDs"); refresh() }
    }

    /// Meeting length and Oliver's bookable hours (his time zone = this Mac's).
    let minutes = 30
    let dayStart = 9, dayEnd = 17

    func start() {
        Task {
            let ok = (try? await store.requestFullAccessToEvents()) ?? false
            guard ok else { status = "Allow Calendar access: System Settings > Privacy & Security > Calendars"; return }
            refresh()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
                Task { @MainActor in OliverCalendar.shared.refresh() }
            }
            NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { _ in
                Task { @MainActor in OliverCalendar.shared.refresh() }
            }
        }
    }

    /// Calendly first (his real rules: buffers, hours, every calendar he connected). Mac Calendar if that fails.
    func refresh() {
        let link = CalendlyBooker.shared.eventURL
        guard !link.isEmpty else { return refreshFromMac() }
        Task {
            do {
                let times = try await Self.calendlyTimes(link)
                slots = times.map { Slot(start: $0) }
                status = times.isEmpty ? "No open Calendly times this week" : ""
                Log.add("calendar", "Calendly: \(times.count) open times")
            } catch {
                Log.add("calendar", "Calendly times failed (\(error.localizedDescription)): using the Mac Calendar")
                refreshFromMac()
            }
        }
    }

    /// Reads open times the way Calendly's own booking page does. Not an official API: may change.
    nonisolated static func calendlyTimes(_ link: String) async throws -> [Date] {
        guard let u = URL(string: link), u.pathComponents.count >= 3 else { throw URLError(.badURL) }
        let profile = u.pathComponents[1], slug = u.pathComponents[2]
        func get(_ s: String) async throws -> [String: Any] {
            let (d, r) = try await URLSession.shared.data(from: URL(string: s)!)
            guard (r as? HTTPURLResponse)?.statusCode == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw URLError(.badServerResponse) }
            return j
        }
        let lookup = try await get("https://calendly.com/api/booking/event_types/lookup?event_type_slug=\(slug)&profile_slug=\(profile)")
        guard let uuid = lookup["uuid"] as? String else { throw URLError(.cannotParseResponse) }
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

    private func refreshFromMac() {
        let all = store.calendars(for: .event)
        calendars = all.map { ($0.calendarIdentifier, $0.title, $0.source.title) }.sorted { $0.title < $1.title }
        let ids = chosenIDs
        let his = all.filter { ids.isEmpty ? $0.title.localizedCaseInsensitiveContains("oliver") : ids.contains($0.calendarIdentifier) }
        guard !his.isEmpty else {
            slots = []
            status = "Pick Oliver's calendar in Settings (⌘,)"
            return
        }
        Log.add("calendar", "Mac Calendar: reading \(his.map { "\($0.title) (\($0.source.title))" }.joined(separator: ", "))")
        let cal = Calendar.current
        let now = Date()
        let end = cal.date(byAdding: .day, value: 8, to: cal.startOfDay(for: now))!
        let busy = store.events(matching: store.predicateForEvents(withStart: now, end: end, calendars: his))
            .filter { !$0.isAllDay && $0.status != .canceled }
            .map { DateInterval(start: $0.startDate, end: $0.endDate) }
        var out: [Slot] = []
        var day = cal.startOfDay(for: now)
        // Next 5 working days, starting from 2 hours out (time to send the invite).
        let earliest = now.addingTimeInterval(2 * 3600)
        var days = 0
        while days < 5, day < end {
            if !cal.isDateInWeekend(day) {
                days += 1
                var t = cal.date(bySettingHour: dayStart, minute: 0, second: 0, of: day)!
                let close = cal.date(bySettingHour: dayEnd, minute: 0, second: 0, of: day)!
                while t.addingTimeInterval(Double(minutes * 60)) <= close {
                    let slot = DateInterval(start: t, duration: Double(minutes * 60))
                    if t >= earliest, !busy.contains(where: { $0.intersects(slot) && $0.end != slot.start && $0.start != slot.end }) {
                        out.append(Slot(start: t))
                    }
                    t = t.addingTimeInterval(Double(minutes * 60))
                }
            }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        slots = out
        status = out.isEmpty ? "No open times in the next 5 working days" : ""
    }

    /// Puts a 30 minute meeting on Oliver's calendar (or this Mac's default calendar if his is read-only).
    func book(start: Date, lead: Lead?, email: String) -> String {
        guard slots.contains(where: { $0.start == start }) else { return "That time isn't open. Offer another." }
        let ids = chosenIDs
        let his = store.calendars(for: .event).filter { ids.isEmpty ? $0.title.localizedCaseInsensitiveContains("oliver") : ids.contains($0.calendarIdentifier) }
        guard let cal = his.first(where: \.allowsContentModifications) ?? store.defaultCalendarForNewEvents else { return "No calendar to write to." }
        let e = EKEvent(eventStore: store)
        e.calendar = cal
        e.startDate = start
        e.endDate = start.addingTimeInterval(Double(minutes * 60))
        e.title = "Clarity intro: \(lead?.name ?? "Prospect")\(lead.map { $0.company.isEmpty ? "" : " (\($0.company))" } ?? "")"
        e.notes = "Booked by the AI agent.\nEmail: \(email)\nPhone: \(lead?.phone ?? "")\nSend the invite to \(email)."
        do { try store.save(e, span: .thisEvent) } catch { return "Couldn't save: \(error.localizedDescription)" }
        refresh()
        let f = DateFormatter(); f.dateFormat = "EEE MMM d, h:mm a"
        return "Booked \(f.string(from: start)) on \(cal.title). Send the invite to \(email)."
    }
}
