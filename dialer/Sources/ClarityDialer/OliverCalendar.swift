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

    func refresh() {
        let all = store.calendars(for: .event)
        calendars = all.map { ($0.calendarIdentifier, $0.title, $0.source.title) }.sorted { $0.title < $1.title }
        let ids = chosenIDs
        let his = all.filter { ids.isEmpty ? $0.title.localizedCaseInsensitiveContains("oliver") : ids.contains($0.calendarIdentifier) }
        guard !his.isEmpty else {
            slots = []
            status = "Pick Oliver's calendar in Settings (⌘,)"
            return
        }
        let cal = Calendar.current
        let now = Date()
        let end = cal.date(byAdding: .day, value: 8, to: cal.startOfDay(for: now))!
        let busy = store.events(matching: store.predicateForEvents(withStart: now, end: end, calendars: his))
            .filter { !$0.isAllDay && $0.availability != .free && $0.status != .canceled }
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
