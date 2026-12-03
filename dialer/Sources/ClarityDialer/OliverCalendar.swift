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
    func load() async {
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
