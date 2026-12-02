import Foundation
import Observation

/// Oliver's open meeting times, read from his Calendly meeting link (Settings). Calendly knows his
/// real calendar, buffers and hours. Refreshes every 5 minutes.
@Observable @MainActor
final class OliverCalendar {
    static let shared = OliverCalendar()

    struct Slot: Identifiable, Hashable { let start: Date; var id: Date { start } }

    private(set) var slots: [Slot] = []
    private(set) var status = ""
    private var timer: Timer?

    func start() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in OliverCalendar.shared.refresh() }
        }
    }

    func refresh() {
        let link = CalendlyBooker.shared.eventURL
        guard !link.isEmpty else {
            slots = []
            status = "Add Oliver's Calendly meeting link in Settings (⌘,)"
            return
        }
        Task {
            do {
                let times = try await Self.calendlyTimes(link)
                slots = times.map { Slot(start: $0) }
                status = times.isEmpty ? "No open Calendly times this week" : ""
                Log.add("calendar", "Calendly: \(times.count) open times")
            } catch {
                status = "Couldn't read Calendly times"
                Log.add("calendar", "Calendly times failed: \(error.localizedDescription)")
            }
        }
    }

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

}
